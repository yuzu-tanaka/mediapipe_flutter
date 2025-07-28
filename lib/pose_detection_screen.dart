import 'dart:async';
import 'dart:io'; // For File

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:video_player/video_player.dart'; // For video confirmation

import 'image_converter.dart';
import 'pose_analysis_screen.dart';
import 'pose_painter.dart';
import 'pose_smoother.dart';
import 'video_recorder_service.dart';

// 画面の状態を管理するためのenum
enum ScreenState {
  initializing,
  livePreview,
  countdownToRecord,
  recording,
  recordCompleted,
}

class PoseDetectionScreen extends StatefulWidget {
  const PoseDetectionScreen({Key? key}) : super(key: key);

  @override
  _PoseDetectionScreenState createState() => _PoseDetectionScreenState();
}

class _PoseDetectionScreenState extends State<PoseDetectionScreen> {
  // 全体の状態管理
  ScreenState _screenState = ScreenState.initializing;

  // カメラ関連
  CameraController? _cameraController;
  List<CameraDescription> _cameras = [];
  int _cameraIndex = 0;
  bool _isProcessing = false;
  Size? _imageSize;

  // ポーズ推定関連
  late PoseDetector _poseDetector;
  late PoseSmoother _poseSmoother;
  List<Pose> _poses = [];

  // 録画サービスと録画データ
  late VideoRecorderService _videoRecorderService;
  String? _recordedVideoPath;
  VideoPlayerController? _videoPlayerController;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  @override
  void dispose() {
    _cameraController?.dispose();
    _videoPlayerController?.dispose();
    _videoRecorderService.state.removeListener(_onRecordingStateChanged);
    _videoRecorderService.dispose();
    _poseDetector.close();
    super.dispose();
  }

  Future<void> _initialize() async {
    if (await _requestPermissions()) {
      _cameras = await availableCameras();
      if (_cameras.isNotEmpty) {
        _cameraIndex = _cameras.indexWhere(
          (c) => c.lensDirection == CameraLensDirection.back,
        );
        if (_cameraIndex == -1) _cameraIndex = 0;
        _poseDetector = PoseDetector(options: PoseDetectorOptions());
        _poseSmoother = PoseSmoother();
        await _initializeCamera();
      } else {
        if (mounted) setState(() => _screenState = ScreenState.livePreview);
      }
    } else {
      if (mounted) setState(() => _screenState = ScreenState.livePreview);
    }
  }

  Future<bool> _requestPermissions() async {
    final cameraStatus = await Permission.camera.request();
    final microphoneStatus = await Permission.microphone.request();
    await Permission.storage.request();
    return cameraStatus.isGranted && microphoneStatus.isGranted;
  }

  Future<void> _initializeCamera() async {
    final camera = _cameras[_cameraIndex];
    _cameraController = CameraController(
      camera,
      ResolutionPreset.high,
      enableAudio: true,
      imageFormatGroup: defaultTargetPlatform == TargetPlatform.android
          ? ImageFormatGroup.nv21
          : ImageFormatGroup.bgra8888,
    );

    try {
      await _cameraController!.initialize();
      if (!mounted) return;

      _videoRecorderService = VideoRecorderService(
        _cameraController!,
        onRecordingStart: () {},
        onRecordingComplete: (videoPath) async {
          // ★★★ 修正点: プレビューを一時停止して警告を防ぐ ★★★
          await _cameraController?.pausePreview();

          if (mounted) {
            if (videoPath != null) {
              setState(() {
                _recordedVideoPath = videoPath;
                _screenState = ScreenState.recordCompleted;
                _initializeVideoPlayer();
              });
            } else {
              _resetToPreview();
            }
          }
        },
      );

      _videoRecorderService.state.addListener(_onRecordingStateChanged);
      await _cameraController!.startImageStream(_processCameraImage);
      setState(() {
        _screenState = ScreenState.livePreview;
      });
    } catch (e) {
      print("Error initializing camera: $e");
    }
  }

  void _onRecordingStateChanged() {
    if (!mounted || _screenState == ScreenState.recordCompleted) {
      return;
    }
    final newState = _videoRecorderService.state.value;
    switch (newState) {
      case RecordingState.waiting:
        setState(() => _screenState = ScreenState.countdownToRecord);
        break;
      case RecordingState.recording:
        setState(() => _screenState = ScreenState.recording);
        break;
      case RecordingState.idle:
        if (_screenState == ScreenState.countdownToRecord || _screenState == ScreenState.recording) {
           if (_recordedVideoPath == null) {
             _resetToPreview();
           }
        }
        break;
    }
  }

  void _processCameraImage(CameraImage image) {
    if (_isProcessing) return;
    _isProcessing = true;

    final inputImage = inputImageFromCameraImage(
      image,
      _cameraController,
      _cameras,
      _cameraIndex,
    );

    if (inputImage == null) {
      _isProcessing = false;
      return;
    }

    _poseDetector.processImage(inputImage).then((poses) {
      final smoothedPoses = poses
          .map((pose) => _poseSmoother.smooth(pose))
          .toList();

      if (mounted) {
        setState(() {
          _poses = smoothedPoses;
          _imageSize = inputImage.metadata?.size;
        });
      }
      _isProcessing = false;
    }).catchError((e) {
      print("Error processing image: $e");
      _isProcessing = false;
    });
  }

  Future<void> _startRecordingSequence() async {
    if (_screenState != ScreenState.livePreview) return;

    await _cameraController?.stopImageStream();
    setState(() {
      _poses = [];
    });
    _videoRecorderService.startRecordingSequence();
  }

  void _switchCamera() {
    if (_cameras.length > 1 && _screenState == ScreenState.livePreview) {
      _cameraController?.dispose().then((_) {
        _initializeCamera();
      });
    }
  }

  Future<void> _resetToPreview() async {
    await _videoPlayerController?.dispose();
    _videoPlayerController = null;
    _videoRecorderService.reset();

    if (mounted) {
      setState(() {
        _recordedVideoPath = null;
        _screenState = ScreenState.livePreview;
        _poses = [];
      });
    }

    if (_cameraController != null) {
      // ★★★ 修正点: プレビューを再開 ★★★
      await _cameraController!.resumePreview();
      if (!_cameraController!.value.isStreamingImages) {
        await _cameraController!.startImageStream(_processCameraImage);
      }
    }
  }

  Future<void> _initializeVideoPlayer() async {
    if (_recordedVideoPath == null) return;
    _videoPlayerController = VideoPlayerController.file(File(_recordedVideoPath!));
    try {
      await _videoPlayerController!.initialize();
      await _videoPlayerController!.setLooping(true);
      if (mounted) setState(() {});
    } catch (e) {
      print("Error initializing video player: $e");
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    switch (_screenState) {
      case ScreenState.initializing:
        return const Center(child: CircularProgressIndicator());
      case ScreenState.recordCompleted:
        return _buildPostRecordingControls();
      default:
        return _buildCameraPreview();
    }
  }

  Widget _buildCameraPreview() {
    if (_cameraController == null || !_cameraController!.value.isInitialized) {
      return const Center(child: Text("カメラを初期化中..."));
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        CameraPreview(_cameraController!),
        CustomPaint(
          painter: PosePainter(
            _poses,
            _imageSize,
            _cameraController!.description.sensorOrientation,
            _cameraController!.value.deviceOrientation,
            _cameras[_cameraIndex].lensDirection,
          ),
        ),
        if (_screenState == ScreenState.countdownToRecord || _screenState == ScreenState.recording)
          _buildCountdownOverlay(),
        Positioned(
          bottom: 40,
          left: 0,
          right: 0,
          child: Center(child: _buildActionButton()),
        ),
        Positioned(
          top: 40,
          right: 20,
          child: IconButton(
            icon: const Icon(Icons.switch_camera, color: Colors.white),
            onPressed: _switchCamera,
          ),
        ),
      ],
    );
  }

  Widget _buildActionButton() {
    if (_screenState == ScreenState.livePreview) {
      return ElevatedButton(
        onPressed: _startRecordingSequence,
        child: const Text('撮影開始'),
        style: ElevatedButton.styleFrom(
          shape: const CircleBorder(),
          padding: const EdgeInsets.all(24),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  Widget _buildCountdownOverlay() {
    return ValueListenableBuilder<int>(
      valueListenable: _videoRecorderService.countdown,
      builder: (context, countdownValue, child) {
        final message = _screenState == ScreenState.countdownToRecord ? '録画開始まで' : '録画中 残り時間';
        return Container(
          color: Colors.black.withOpacity(0.5),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(message, style: const TextStyle(color: Colors.white, fontSize: 24)),
                Text(
                  '$countdownValue',
                  style: const TextStyle(color: Colors.white, fontSize: 48, fontWeight: FontWeight.bold),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildPostRecordingControls() {
    return SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(8.0),
            child: Text("録画が完了しました", style: Theme.of(context).textTheme.headlineSmall),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(8.0),
              child: (_videoPlayerController != null && _videoPlayerController!.value.isInitialized)
                  ? AspectRatio(
                      aspectRatio: _videoPlayerController!.value.aspectRatio,
                      child: VideoPlayer(_videoPlayerController!),
                    )
                  : const Center(child: CircularProgressIndicator()),
            ),
          ),
          if (_videoPlayerController != null && _videoPlayerController!.value.isInitialized)
            IconButton(
              icon: Icon(_videoPlayerController!.value.isPlaying ? Icons.pause : Icons.play_arrow),
              onPressed: () {
                setState(() {
                  _videoPlayerController!.value.isPlaying
                      ? _videoPlayerController!.pause()
                      : _videoPlayerController!.play();
                });
              },
            ),
          const SizedBox(height: 20),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              ElevatedButton.icon(
                icon: const Icon(Icons.analytics),
                label: const Text('分析'),
                onPressed: () {
                  if (_recordedVideoPath != null) {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (context) => PoseAnalysisScreen(videoPath: _recordedVideoPath!),
                      ),
                    ).then((_) => _resetToPreview());
                  }
                },
              ),
              ElevatedButton.icon(
                icon: const Icon(Icons.replay),
                label: const Text('再撮影'),
                onPressed: _resetToPreview,
                style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
              ),
            ],
          ),
          const SizedBox(height: 20),
        ],
      ),
    );
  }
}