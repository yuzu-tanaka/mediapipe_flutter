import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new/ffmpeg_kit_config.dart';
import 'package:ffmpeg_kit_flutter_new/return_code.dart';
import 'package:flutter/material.dart';
import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';
import 'package:image_gallery_saver_plus/image_gallery_saver_plus.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

import 'best_pose_analyzer.dart';
import 'inquiry_screen.dart';

// ★★★ 修正点: 状態をより細かく管理 ★★★
enum AnalysisStatus {
  preparing,
  splittingFrames, // フレーム分割中
  analyzing,       // ポーズ分析中
  creatingVideo,   // 動画作成中
  done,
  failed
}

class PoseAnalysisScreen extends StatefulWidget {
  final String videoPath;

  const PoseAnalysisScreen({Key? key, required this.videoPath}) : super(key: key);

  @override
  _PoseAnalysisScreenState createState() => _PoseAnalysisScreenState();
}

class _PoseAnalysisScreenState extends State<PoseAnalysisScreen> {
  late VideoPlayerController _videoController;
  late PoseDetector _poseDetector;

  AnalysisStatus _status = AnalysisStatus.preparing;
  String _statusMessage = '分析の準備をしています...';
  double _analysisProgress = 0.0;
  List<Uint8List> _bestPoseImages = [];

  @override
  void initState() {
    super.initState();
    _poseDetector = PoseDetector(options: PoseDetectorOptions());
    _videoController = VideoPlayerController.file(File(widget.videoPath))
      ..initialize().then((_) {
        if (mounted) {
          _analyzeVideo();
        }
      });
  }

  @override
  void dispose() {
    _videoController.dispose();
    _poseDetector.close();
    super.dispose();
  }

  Future<void> _savePoseImage(String inputPath, String outputPath, Pose pose, ui.Image image) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final paint = Paint()
      ..color = Colors.red
      ..strokeWidth = image.width / 150
      ..style = PaintingStyle.stroke;
    final circlePaint = Paint()..color = Colors.red;

    canvas.drawImage(image, Offset.zero, Paint());

    void drawLine(PoseLandmarkType type1, PoseLandmarkType type2) {
      final landmark1 = pose.landmarks[type1];
      final landmark2 = pose.landmarks[type2];
      if (landmark1 != null && landmark2 != null) {
        canvas.drawLine(Offset(landmark1.x, landmark1.y), Offset(landmark2.x, landmark2.y), paint);
      }
    }

    for (final landmark in pose.landmarks.values) {
      canvas.drawCircle(Offset(landmark.x, landmark.y), image.width / 300, circlePaint);
    }

    drawLine(PoseLandmarkType.leftShoulder, PoseLandmarkType.rightShoulder);
    drawLine(PoseLandmarkType.leftHip, PoseLandmarkType.rightHip);
    drawLine(PoseLandmarkType.leftShoulder, PoseLandmarkType.leftHip);
    drawLine(PoseLandmarkType.rightShoulder, PoseLandmarkType.rightHip);
    drawLine(PoseLandmarkType.leftShoulder, PoseLandmarkType.leftElbow);
    drawLine(PoseLandmarkType.leftElbow, PoseLandmarkType.leftWrist);
    drawLine(PoseLandmarkType.rightShoulder, PoseLandmarkType.rightElbow);
    drawLine(PoseLandmarkType.rightElbow, PoseLandmarkType.rightWrist);
    drawLine(PoseLandmarkType.leftHip, PoseLandmarkType.leftKnee);
    drawLine(PoseLandmarkType.leftKnee, PoseLandmarkType.leftAnkle);
    drawLine(PoseLandmarkType.rightHip, PoseLandmarkType.rightKnee);
    drawLine(PoseLandmarkType.rightKnee, PoseLandmarkType.rightAnkle);

    final picture = recorder.endRecording();
    final renderedImage = await picture.toImage(image.width, image.height);
    final byteData = await renderedImage.toByteData(format: ui.ImageByteFormat.png);

    if (byteData != null) {
      await File(outputPath).writeAsBytes(byteData.buffer.asUint8List());
    }
  }

  Future<void> _analyzeVideo() async {
    if (_status != AnalysisStatus.preparing) return;

    final tempDir = await getTemporaryDirectory();
    final framesDir = Directory('${tempDir.path}/frames');
    final annotatedFramesDir = Directory('${tempDir.path}/annotated_frames');

    try {
      if (await framesDir.exists()) await framesDir.delete(recursive: true);
      if (await annotatedFramesDir.exists()) await annotatedFramesDir.delete(recursive: true);
      await framesDir.create();
      await annotatedFramesDir.create();

      // 1. フレーム分割
      setState(() {
        _status = AnalysisStatus.splittingFrames;
        _statusMessage = 'ステップ1/3: フレームを分割中...';
      });
      const frameRate = 10;
      final String outputPath = '${framesDir.path}/frame_%04d.png';
      final String command = '-i ${widget.videoPath} -r $frameRate $outputPath';
      final session = await FFmpegKit.execute(command);
      final returnCode = await session.getReturnCode();
      if (!ReturnCode.isSuccess(returnCode)) throw Exception("FFmpeg (frame splitting) failed");

      final frameFiles = framesDir.listSync().whereType<File>().toList()..sort((a, b) => a.path.compareTo(b.path));
      if (frameFiles.isEmpty) throw Exception("No frames extracted");

      // 2. ポーズ推定と描画
      setState(() {
        _status = AnalysisStatus.analyzing;
        _statusMessage = 'ステップ2/3: ポーズを分析・描画中...';
        _analysisProgress = 0.0;
      });
      final frameData = <PoseFrameData>[];
      for (int i = 0; i < frameFiles.length; i++) {
        final frameFile = frameFiles[i];
        final inputImage = InputImage.fromFilePath(frameFile.path);
        final poses = await _poseDetector.processImage(inputImage);

        final imageBytes = await frameFile.readAsBytes();
        if (poses.isNotEmpty) {
          frameData.add(PoseFrameData(imageBytes: imageBytes, pose: poses.first));
          final codec = await ui.instantiateImageCodec(imageBytes);
          final frameInfo = await codec.getNextFrame();
          await _savePoseImage(
            frameFile.path,
            '${annotatedFramesDir.path}/frame_${i.toString().padLeft(4, '0')}.png',
            poses.first,
            frameInfo.image,
          );
        } else {
          await frameFile.copy('${annotatedFramesDir.path}/frame_${i.toString().padLeft(4, '0')}.png');
        }

        if (mounted) {
          setState(() => _analysisProgress = (i + 1) / frameFiles.length);
        }
      }

      // 3. 動画の再結合と保存
      setState(() {
        _status = AnalysisStatus.creatingVideo;
        _statusMessage = 'ステップ3/3: 分析結果ビデオを作成中...';
      });

      final String timestamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
      final String annotatedVideoPath = '${tempDir.path}/annotated_video_$timestamp.mp4';
      final String ffmpegCommand =
          '-r $frameRate -i ${annotatedFramesDir.path}/frame_%04d.png -c:v libx264 -pix_fmt yuv420p -y $annotatedVideoPath';
      final videoSession = await FFmpegKit.execute(ffmpegCommand);
      final videoReturnCode = await videoSession.getReturnCode();

      if (ReturnCode.isSuccess(videoReturnCode)) {
        await ImageGallerySaverPlus.saveFile(annotatedVideoPath, name: 'analyzed_video_$timestamp.mp4');
      } else {
        throw Exception("FFmpeg (video creation) failed");
      }

      // 4. ベストポーズ分析
      if (frameData.isNotEmpty) {
        final analyzer = BestPoseAnalyzer(frameData);
        _bestPoseImages = analyzer.analyze().values.toList();
        setState(() => _status = AnalysisStatus.done);
      } else {
        throw Exception("No poses detected in any frame.");
      }
    } catch (e, s) {
      print("Error analyzing video: $e");
      print("Stack trace: $s");
      if (mounted) setState(() => _status = AnalysisStatus.failed);
    } finally {
      if (await framesDir.exists()) await framesDir.delete(recursive: true);
      if (await annotatedFramesDir.exists()) await annotatedFramesDir.delete(recursive: true);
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
    switch (_status) {
      case AnalysisStatus.preparing:
      case AnalysisStatus.splittingFrames:
      case AnalysisStatus.creatingVideo:
        return Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const CircularProgressIndicator(), // 不確定なプログレスバー
              const SizedBox(height: 20),
              Text(_statusMessage),
            ],
          ),
        );
      case AnalysisStatus.analyzing:
        return Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              CircularProgressIndicator(value: _analysisProgress), // 確定的なプログレスバー
              const SizedBox(height: 20),
              Text(_statusMessage),
              Text('${(_analysisProgress * 100).toStringAsFixed(0)}%'),
            ],
          ),
        );
      case AnalysisStatus.done:
        return _buildResultsView();
      case AnalysisStatus.failed:
        return _buildFallbackView();
    }
  }

  Widget _buildFallbackView() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.error_outline, color: Colors.red, size: 60),
          const SizedBox(height: 20),
          const Text('分析に失敗しました。'),
          const SizedBox(height: 20),
          ElevatedButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('再撮影に戻る'),
          )
        ],
      ),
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
