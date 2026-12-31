import 'dart:async';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:image/image.dart' as img;

import '../face_recognition_util.dart';
import '../face_recognizer.dart';
import '../spoof_detector.dart';
import 'camera_utils.dart';

/// How the screens create their recognizer. A variable so that tests can
/// replace it: the real one needs a model and a native library.
Future<FaceRecognizer> Function(FaceRecognizerRequest request)
createRecognizer = defaultCreateRecognizer;

/// The production value of [createRecognizer].
Future<FaceRecognizer> defaultCreateRecognizer(FaceRecognizerRequest r) =>
    FaceRecognizer.create(modelAsset: r.modelAsset, modelBytes: r.modelBytes);

/// How the detection screen creates its spoof detector, replaceable likewise.
SpoofDetector Function(String modelAsset) createSpoofDetector =
    defaultCreateSpoofDetector;

/// The production value of [createSpoofDetector].
SpoofDetector defaultCreateSpoofDetector(String modelAsset) =>
    SpoofDetector(modelAsset: modelAsset);

/// The model a screen was given.
class FaceRecognizerRequest {
  final String? modelAsset;
  final Uint8List? modelBytes;

  const FaceRecognizerRequest({this.modelAsset, this.modelBytes});
}

/// One analysed camera frame.
class AnalyzedFrame {
  final CameraImage _image;
  final CameraInputImage _input;

  /// The closest (largest) face, or null when there is none.
  final Face? face;

  const AnalyzedFrame(this._image, this._input, this.face);

  /// Size of the upright frame, the space [Face.boundingBox] is in.
  Size get size => _input.uprightSize;

  /// Width of [face] as a fraction of the upright frame's width.
  double get faceWidthFraction =>
      (face?.boundingBox.width ?? 0) / _input.uprightSize.width;

  /// Head yaw in degrees, negative when the person turns to their own right,
  /// on both platforms. Mirrored pixels make ML Kit report the opposite sign.
  double? get yaw {
    final y = face?.headEulerAngleY;
    return y == null || !_input.pixelsMirrored ? y : -y;
  }

  /// Decodes the frame to upright RGB, or returns null if it can't be decoded.
  img.Image? decode() {
    final frame = FaceRecognitionUtil.cameraImageToImage(_image);
    if (frame == null || _input.rotationDegrees == 0) return frame;
    return img.copyRotate(frame, angle: _input.rotationDegrees);
  }
}

/// Passes camera frames on until [onImage] is cleared.
///
/// The camera plugin keeps the callback of a disposed camera until the next one
/// streams. Given this instead, it doesn't keep the screen, and the faces it was
/// matching against, in memory along with it.
class FrameRelay {
  /// Receives the frames.
  void Function(CameraImage image)? onImage;

  /// Creates a relay to [onImage].
  FrameRelay(this.onImage);

  /// Takes a frame from the camera.
  void add(CameraImage image) => onImage?.call(image);
}

/// Owns the camera and the face detector for a screen: starts them, analyses
/// one frame at a time, releases the camera while the app is in the background
/// and starts it again afterwards.
///
/// No callback runs after [dispose].
class FaceCameraSession with WidgetsBindingObserver {
  /// Called for each analysed frame. The next frame waits for it to finish.
  final Future<void> Function(AnalyzedFrame frame) onFrame;

  /// Called when the camera has started, and again after each restart.
  final VoidCallback onStarted;

  /// Called when the camera was released because the app left the foreground.
  final VoidCallback onStopped;

  /// Called with a message for the user when the camera can't be used.
  final ValueChanged<String> onError;

  /// Whether a frame would be of any use now. While it isn't, frames are
  /// dropped before the costly face detection.
  final bool Function() wantsFrame;

  /// Whether the user sees this screen. A covered one doesn't take the camera
  /// from another.
  final bool Function() isCurrent;

  FaceCameraSession({
    required this.onFrame,
    required this.isCurrent,
    required this.wantsFrame,
    required this.onStarted,
    required this.onStopped,
    required this.onError,
  });

  final FaceDetector _detector = FaceDetector(
    options: FaceDetectorOptions(
      performanceMode: FaceDetectorMode.fast,
      enableClassification: true,
      enableTracking: true,
    ),
  );

  CameraController? _controller;
  FrameRelay? _frames;
  CameraDescription? _camera;
  Future<void>? _analysis;
  bool _observing = false;
  bool _inBackground = false;
  bool _ended = false;

  /// Whether another screen has the camera; see [reclaim].
  bool _lost = false;
  bool _disposed = false;

  // Bumped by every start and stop, so work begun before it can tell it is
  // out of date when an await returns.
  int _generation = 0;

  // The platform side has a single camera and its dispose ignores which one was
  // meant, so across all sessions a camera must be let go before the next one
  // is created. Otherwise the late dispose closes the new camera.
  static FaceCameraSession? _owner;
  static Future<void>? _releasing;

  /// Forgets the state shared between sessions, which a widget test that ends
  /// with a camera open would pass on to the next.
  static void resetForTest() {
    _owner = null;
    _releasing = null;
  }

  /// The controller to preview, or null while the camera isn't running.
  CameraController? get controller =>
      (_controller?.value.isInitialized ?? false) ? _controller : null;

  /// Whether the preview is a mirror image of the analysed frames.
  bool get previewMirrored =>
      defaultTargetPlatform != TargetPlatform.iOS &&
      _camera?.lensDirection == CameraLensDirection.front;

  /// Opens the front camera (or the only one) and starts analysing.
  Future<void> start() async {
    if (_disposed || _ended) return;
    if (!_observing) {
      _observing = true;
      WidgetsBinding.instance.addObserver(this);
      final state = WidgetsBinding.instance.lifecycleState;
      _inBackground =
          state == AppLifecycleState.paused ||
          state == AppLifecycleState.hidden;
    }
    // didChangeAppLifecycleState starts the camera on return.
    if (_inBackground) return;

    _lost = false;
    final generation = ++_generation;
    bool stale() => _disposed || generation != _generation;
    try {
      final cameras = await availableCameras();
      if (stale()) return;
      if (cameras.isEmpty) {
        onError('No camera found.');
        return;
      }
      final camera = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.front,
        orElse: () => cameras.first,
      );
      final controller = CameraController(
        camera,
        ResolutionPreset.medium,
        enableAudio: false,
        // The two layouts FaceRecognitionUtil.cameraImageToImage can decode.
        imageFormatGroup: defaultTargetPlatform == TargetPlatform.iOS
            ? ImageFormatGroup.bgra8888
            : ImageFormatGroup.nv21,
      );
      while (_releasing != null || (_owner != null && _owner != this)) {
        final owner = _owner;
        if (owner != null && owner != this) {
          if (!isCurrent()) {
            _lost = true;
            return;
          }
          owner._lost = true;
          unawaited(owner._release());
        }
        // A camera that hangs must not block all later ones.
        final releasing = _releasing;
        await releasing?.timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            if (identical(_releasing, releasing)) _releasing = null;
          },
        );
        if (stale()) return;
      }
      _owner = this;
      _camera = camera;
      _controller = controller;
      await controller.initialize();
      if (stale()) return; // Whoever made it stale released the controller.
      final frames = FrameRelay((image) => _onImage(image, generation));
      _frames = frames;
      await controller.startImageStream(frames.add);
      if (stale()) return;
      onStarted();
      // Say it once: the controller keeps the error after a recovery.
      String? reported;
      void report() {
        final error = controller.value.errorDescription;
        if (stale() || error == null || error == reported) return;
        reported = error;
        onError('Camera error: $error');
      }

      controller.addListener(report);
      report(); // It may have failed while it was opening.
    } catch (e) {
      if (stale()) return;
      unawaited(_release());
      onError(_describe(e));
    }
  }

  /// Starts again if another screen took the camera. Call this when the screen
  /// becomes visible.
  void reclaim() {
    if (_lost) unawaited(start());
  }

  static String _describe(Object error) {
    if (error is CameraException) {
      switch (error.code) {
        case 'CameraAccessDenied':
        case 'CameraAccessDeniedWithoutPrompt':
          return 'Camera permission denied. Allow it in the app settings.';
        case 'CameraAccessRestricted':
          return 'Camera use is restricted on this device.';
      }
      return 'Camera error: ${error.description ?? error.code}';
    }
    return 'Camera error: $error';
  }

  void _onImage(CameraImage image, int generation) {
    // Drop frames that arrive while one is being analysed.
    if (_disposed || generation != _generation || _analysis != null) return;
    if (!wantsFrame()) return;
    _analysis = _analyze(image, generation).whenComplete(() {
      _analysis = null;
    });
  }

  Future<void> _analyze(CameraImage image, int generation) async {
    try {
      final input = inputImageFromCameraImage(
        image,
        _camera!,
        _controller!.value.deviceOrientation,
        WidgetsBinding.instance.platformDispatcher.displays.firstOrNull?.size ??
            Size.zero,
      );
      if (input == null) {
        onError('Unsupported camera frame format.');
        return;
      }
      final faces = await _detector.processImage(input.inputImage);
      if (_disposed || generation != _generation) return;

      Face? closest;
      for (final face in faces) {
        if (closest == null || _area(face) > _area(closest)) closest = face;
      }
      await onFrame(AnalyzedFrame(image, input, closest));
    } catch (e, stack) {
      if (_disposed || generation != _generation) return;
      debugPrint('face_recognition_engine: frame failed: $e\n$stack');
      onError('Could not analyse the camera image.');
    }
  }

  static double _area(Face face) =>
      face.boundingBox.width * face.boundingBox.height;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // `inactive` is ignored on purpose: a permission prompt causes it, and
    // releasing the camera then would restart it in a loop.
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        if (_inBackground) return;
        _inBackground = true;
        unawaited(_release());
        onStopped();
      case AppLifecycleState.resumed:
        if (!_inBackground) return;
        _inBackground = false;
        // Also retries after an error, e.g. once permission was granted in the
        // system settings.
        unawaited(start());
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  /// Releases the camera for good and completes once the platform has let go of
  /// it. Returning to the foreground doesn't start it again.
  ///
  /// Await this before leaving with a result: the platform side has a single
  /// camera, so a late release would stop the one the next screen just opened.
  Future<void> release() {
    _ended = true;
    return _release();
  }

  Future<void> _release() async {
    _generation++;
    final controller = _controller;
    _controller = null;
    if (_owner == this) _owner = null;
    if (controller == null) return _releasing;
    final done = Completer<void>();
    _releasing = done.future;
    _frames?.onImage = null;
    _frames = null;
    try {
      // Waits for a pending initialize by itself.
      await controller.dispose();
    } catch (_) {
      // Of no use to anyone once the camera is being let go.
    }
    if (identical(_releasing, done.future)) _releasing = null;
    done.complete();
  }

  /// Releases the camera and the detector.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_observing) WidgetsBinding.instance.removeObserver(this);
    unawaited(release());
    // Don't close the detector under a frame it is still working on.
    unawaited(
      (_analysis ?? Future<void>.value())
          .then((_) => _detector.close())
          .catchError((Object _) {}),
    );
  }
}
