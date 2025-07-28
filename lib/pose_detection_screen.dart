import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_mlkit_pose_detection/google_mlkit_pose_detection.dart';
import 'package:permission_handler/permission_handler.dart';

import 'image_converter.dart';
import 'pose_analysis_screen.dart'; // 追加
import 'pose_painter.dart';
import 'pose_smoother.dart';
import 'video_recorder_service.dart';

class PoseDetectionScreen extends StatefulWidget {
  const PoseDetectionScreen({Key? key}) : super(key: key);

  @override
  _PoseDetectionScreenState createState() => _PoseDetectionScreenState();
}

class _PoseDetectionScreenState extends State<PoseDetectionScreen> {
  // カメラ関連
  CameraController? _cameraController;
  List<CameraDescription> _cameras = [];
  int _cameraIndex = 0;
  bool _isCameraInitialized = false;
  bool _isProcessing = false;
  Size? _imageSize;

  // ポーズ推定関連
  late PoseDetector _poseDetector;
  late PoseSmoother _poseSmoother;
  List<Pose> _poses = [];

  // 録画サービス
  late VideoRecorderService _videoRecorderService;
  RecordingState _recordingState = RecordingState.idle;

  @override
  void initState() {
    super.initState();
    _initialize();
  }

  @override
  void dispose() {
    _cameraController?.dispose();
    _poseDetector.close();
    _videoRecorderService.dispose();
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
      }
    }
  }

  Future<bool> _requestPermissions() async {
    final cameraStatus = await Permission.camera.request();
    final microphoneStatus = await Permission.microphone.request();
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
        onRecordingStart: () {
          if (mounted) {
            setState(() {
              _recordingState = RecordingState.recording;
            });
          }
        },
        onRecordingComplete: (videoPath) {
          if (mounted) {
            setState(() {
              _recordingState = RecordingState.idle;
            });
            if (videoPath != null) {
              print("録画完了！ビデオパス: $videoPath");
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (context) => PoseAnalysisScreen(videoPath: videoPath),
                ),
              );
            }
            // 録画が完了したら、再度リアルタイムプレビューを開始する
            _cameraController?.startImageStream(_processCameraImage);
          }
        },
      );

      // リアルタイムプレビューを開始
      await _cameraController!.startImageStream(_processCameraImage);

      setState(() {
        _isCameraInitialized = true;
      });
    } catch (e) {
      print("Error initializing camera: $e");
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
    if (_recordingState != RecordingState.idle) return;

    // リアルタイムプレビューを停止
    await _cameraController?.stopImageStream();

    setState(() {
      _recordingState = RecordingState.waiting;
      _poses = []; // ポーズの描画をクリア
    });

    _videoRecorderService.startRecordingSequence();
  }

  void _switchCamera() {
    if (_cameras.length > 1 && _recordingState == RecordingState.idle) {
      _cameraIndex = (_cameraIndex + 1) % _cameras.length;
      _initializeCamera();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_isCameraInitialized) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    return Scaffold(
      body: Stack(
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
          if (_recordingState != RecordingState.idle)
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
      ),
    );
  }

  Widget _buildActionButton() {
    if (_recordingState == RecordingState.idle) {
      return ElevatedButton(
        onPressed: _startRecordingSequence,
        child: const Text('録画開始'),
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
        final state = _videoRecorderService.state.value;
        final String message =
            state == RecordingState.waiting ? '録画開始まで' : '録画中';
        return Container(
          color: Colors.black.withOpacity(0.5),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  message,
                  style: const TextStyle(color: Colors.white, fontSize: 24),
                ),
                Text(
                  '$countdownValue',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 48,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
