import 'dart:io';
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit_config.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:ffmpeg_kit_flutter_new/statistics.dart';
import 'package:flutter/material.dart';
import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

import 'best_pose_analyzer.dart';
import 'image_converter.dart';
import 'inquiry_screen.dart';

class PoseAnalysisScreen extends StatefulWidget {
  final String videoPath;

  const PoseAnalysisScreen({Key? key, required this.videoPath}) : super(key: key);

  @override
  _PoseAnalysisScreenState createState() => _PoseAnalysisScreenState();
}

class _PoseAnalysisScreenState extends State<PoseAnalysisScreen> {
  late VideoPlayerController _videoController;
  late PoseDetector _poseDetector;

  bool _isAnalyzing = false;
  double _analysisProgress = 0.0;
  List<Uint8List> _bestPoseImages = [];

  @override
  void initState() {
    super.initState();
    _poseDetector = PoseDetector(options: PoseDetectorOptions());
    _videoController = VideoPlayerController.file(File(widget.videoPath))
      ..initialize().then((_) {
        if (mounted) {
          setState(() {});
        }
      });

    FFmpegKitConfig.enableStatisticsCallback((Statistics statistics) {
      if (mounted) {
        setState(() {
          _analysisProgress = statistics.time / (_videoController.value.duration.inMilliseconds / 1000.0);
        });
      }
    });
  }

  @override
  void dispose() {
    _videoController.dispose();
    _poseDetector.close();
    FFmpegKitConfig.disableStatisticsCallback();
    super.dispose();
  }

  Future<void> _analyzeVideo() async {
    if (_isAnalyzing) return;

    setState(() {
      _isAnalyzing = true;
      _analysisProgress = 0.0;
      _bestPoseImages.clear();
    });

    final tempDir = await getTemporaryDirectory();
    final framesDir = Directory('${tempDir.path}/frames');
    if (await framesDir.exists()) {
      await framesDir.delete(recursive: true);
    }
    await framesDir.create();

    final frameData = <PoseFrameData>[];

    try {
      final String outputPath = '${framesDir.path}/frame_%04d.png';
      final String command = '-i ${widget.videoPath} -r 30 $outputPath';

      final session = await FFmpegKit.execute(command);
      final returnCode = await session.getReturnCode();

      if (!ReturnCode.isSuccess(returnCode)) {
        throw Exception("FFmpeg process failed with return code $returnCode");
      }

      final frameFiles = framesDir.listSync().whereType<File>().toList();
      frameFiles.sort((a, b) => a.path.compareTo(b.path)); // ファイル名でソート

      final totalFrames = frameFiles.length;
      int processedFrames = 0;

      for (final frameFile in frameFiles) {
        final imageBytes = await frameFile.readAsBytes();
        final inputImage = await inputImageFromBytes(imageBytes);

        if (inputImage != null) {
          final poses = await _poseDetector.processImage(inputImage);
          if (poses.isNotEmpty) {
            frameData.add(PoseFrameData(imageBytes: imageBytes, pose: poses.first));
          }
        }

        processedFrames++;
        if (mounted) {
          setState(() {
            _analysisProgress = totalFrames > 0 ? processedFrames / totalFrames : 1.0;
          });
        }
      }

      if (frameData.isNotEmpty) {
        final analyzer = BestPoseAnalyzer(frameData);
        final results = analyzer.analyze();
        _bestPoseImages = [
          results['top'] ?? Uint8List(0),
          results['right'] ?? Uint8List(0),
          results['bottom'] ?? Uint8List(0),
          results['left'] ?? Uint8List(0),
        ];
      }
    } catch (e) {
      print("Error analyzing video: $e");
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('動画の分析中にエラーが発生しました。')),
        );
      }
    } finally {
      if (await framesDir.exists()) {
        await framesDir.delete(recursive: true);
      }
      if (mounted) {
        setState(() {
          _isAnalyzing = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('分析結果')),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_isAnalyzing) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            CircularProgressIndicator(value: _analysisProgress),
            const SizedBox(height: 20),
            Text('分析中... ${(_analysisProgress * 100).toStringAsFixed(0)}%'),
          ],
        ),
      );
    }

    if (_bestPoseImages.isNotEmpty) {
      return _buildResultsView();
    }

    return _buildVideoView();
  }

  Widget _buildVideoView() {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (_videoController.value.isInitialized)
          AspectRatio(
            aspectRatio: _videoController.value.aspectRatio,
            child: VideoPlayer(_videoController),
          )
        else
          const Padding(
            padding: EdgeInsets.all(16.0),
            child: Center(child: CircularProgressIndicator()),
          ),
        const SizedBox(height: 20),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
              icon: Icon(_videoController.value.isPlaying ? Icons.pause : Icons.play_arrow),
              onPressed: () {
                setState(() {
                  _videoController.value.isPlaying
                      ? _videoController.pause()
                      : _videoController.play();
                });
              },
            ),
            IconButton(
              icon: const Icon(Icons.replay),
              onPressed: () => _videoController.seekTo(Duration.zero),
            ),
          ],
        ),
        const SizedBox(height: 20),
        ElevatedButton(onPressed: _analyzeVideo, child: const Text('この動画を分析する')),
      ],
    );
  }

  Widget _buildResultsView() {
    final List<Map<String, dynamic>> displayOrder = [
      {'label': 'ベストポーズ(上)', 'image': _bestPoseImages.isNotEmpty ? _bestPoseImages[0] : Uint8List(0)},
      {'label': 'ベストポーズ(右)', 'image': _bestPoseImages.length > 1 ? _bestPoseImages[1] : Uint8List(0)},
      {'label': 'ベストポーズ(下)', 'image': _bestPoseImages.length > 2 ? _bestPoseImages[2] : Uint8List(0)},
      {'label': 'ベストポーズ(左)', 'image': _bestPoseImages.length > 3 ? _bestPoseImages[3] : Uint8List(0)},
    ];

    return Column(
      children: [
        Expanded(
          child: GridView.builder(
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              crossAxisSpacing: 4,
              mainAxisSpacing: 4,
            ),
            itemCount: 4,
            itemBuilder: (context, index) {
              final item = displayOrder[index];
              final imageBytes = item['image'] as Uint8List;
              return Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(4),
                    color: Colors.black,
                    child: Text(
                      item['label'] as String,
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                    ),
                  ),
                  Expanded(
                    child: Container(
                      margin: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        border: Border.all(color: Colors.grey),
                        image: imageBytes.isNotEmpty
                            ? DecorationImage(image: MemoryImage(imageBytes), fit: BoxFit.contain)
                            : null,
                      ),
                      child: imageBytes.isEmpty ? const Center(child: Text('No Image')) : null,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(16.0),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              ElevatedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('再撮影')),
              ElevatedButton(
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => InquiryScreen(poseImages: _bestPoseImages),
                    ),
                  );
                },
                child: const Text('問い合わせ'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
