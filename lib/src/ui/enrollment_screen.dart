import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

import '../face_recognition_util.dart';
import '../face_recognizer.dart';
import '../recognition_config.dart';
import 'face_camera_session.dart';
import 'face_overlay_painter.dart';
import 'results.dart';
import 'screen_scaffold.dart';

/// One angle the user is guided to present during enrollment.
class _PoseStep {
  /// Imperative prompt shown while the user is getting into the pose,
  /// e.g. "Turn your head right".
  final String label;

  /// Noun form of the same pose, e.g. "the right profile". Reads correctly
  /// when embedded in a sentence such as "Hold still, capturing ...".
  final String poseName;

  final IconData icon;

  /// True when the head pose (yaw = `headEulerAngleY`, pitch =
  /// `headEulerAngleX`, both degrees) satisfies this step.
  final bool Function(double yaw, double pitch) matches;

  const _PoseStep(this.label, this.poseName, this.icon, this.matches);
}

/// Full-screen guided, auto-capturing multi-angle enrollment.
///
/// Walks the user through a few head poses and captures one face embedding per
/// pose, then pops with an [EnrollmentResult]. Pops with null if dismissed.
/// Prefer launching it via `FaceRecognitionKit.enroll`.
///
/// Being popped is how it returns, so push it on a route: as the only page of an
/// app it would leave nothing on screen.
class EnrollmentScreen extends StatefulWidget {
  /// Number of poses and the face-size quality gate.
  final RecognitionConfig config;

  /// Asset key of the MobileFaceNet model (declared in your app's pubspec), or
  /// supply [modelBytes] instead. One of the two is required.
  final String? modelAsset;

  /// The MobileFaceNet model's bytes. Takes precedence over [modelAsset].
  final Uint8List? modelBytes;

  /// Title shown in the app bar.
  final String title;

  /// Colour of the title, icons and face box. Defaults to the `material_ui`
  /// theme's primary colour, so pass it when your app uses another theme.
  final Color? accentColor;

  /// Creates the guided enrollment screen.
  const EnrollmentScreen({
    super.key,
    this.config = const RecognitionConfig(),
    this.modelAsset,
    this.modelBytes,
    this.title = 'Enroll Face',
    this.accentColor,
  });

  @override
  State<EnrollmentScreen> createState() => _EnrollmentScreenState();
}

class _EnrollmentScreenState extends State<EnrollmentScreen> {
  // Pose thresholds for enrollment (degrees). Modest so they are easy to hit
  // while still producing meaningfully different angles.
  static const double _yawTarget = 15;
  static const double _pitchTarget = 12;

  // Frames the pose must hold before capture, to avoid a blurry in-between shot.
  static const int _requiredStableFrames = 5;

  // Similarity to the front view already captured below which a front view is of
  // someone else. Far below what recognition needs, so that nobody is taken for
  // a stranger who could have been recognised later.
  static const double _strangerSimilarity = 0.5;

  static final List<_PoseStep> _allSteps = [
    _PoseStep(
      'Look straight ahead',
      'the front view',
      Icons.face,
      (yaw, pitch) => yaw.abs() < 8 && pitch.abs() < 12,
    ),
    // AnalyzedFrame.yaw is negative when the user turns to their own right.
    _PoseStep(
      'Turn your head right',
      'the right profile',
      Icons.arrow_forward,
      (yaw, pitch) => yaw <= -_yawTarget,
    ),
    _PoseStep(
      'Turn your head left',
      'the left profile',
      Icons.arrow_back,
      (yaw, pitch) => yaw >= _yawTarget,
    ),
    _PoseStep(
      'Tilt your head up',
      'the upward tilt',
      Icons.arrow_upward,
      (yaw, pitch) => pitch >= _pitchTarget,
    ),
    _PoseStep(
      'Tilt your head down',
      'the downward tilt',
      Icons.arrow_downward,
      (yaw, pitch) => pitch <= -_pitchTarget,
    ),
  ];

  late final FaceCameraSession _session = FaceCameraSession(
    onFrame: _onFrame,
    wantsFrame: _wantsFrame,
    isCurrent: () => _isCurrent,
    onStarted: _onCameraStarted,
    onStopped: _onCameraStopped,
    onError: _onError,
  );

  FaceRecognizer? _recognizer;
  late final List<_PoseStep> _steps;

  final List<List<double>> _collected = [];
  img.Image? _photoImage;
  int _stepIndex = 0;
  int _stableFrames = 0;
  int? _trackingId;

  /// Whether someone else may have taken over since the last capture or check.
  bool _personUnsure = false;
  int _strangerFrames = 0;
  bool _flash = false;

  bool _done = false;
  bool _failed = false;
  String _status = 'Initializing camera...';

  Rect? _faceRect;
  Size _imageSize = Size.zero;

  @override
  void initState() {
    super.initState();
    final samples = widget.config.enrollSamples.clamp(1, _allSteps.length);
    _steps = _allSteps.take(samples).toList();
    unawaited(_init());
  }

  /// Finishes leaving once whatever covers this screen is gone.
  VoidCallback? _leaveWhenCurrent;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_isCurrent) return;
    _session.reclaim();
    if (_leaveWhenCurrent case final leave?) {
      _leaveWhenCurrent = null;
      WidgetsBinding.instance.addPostFrameCallback((_) => leave());
    }
  }

  Future<void> _init() async {
    try {
      final recognizer = await createRecognizer(
        FaceRecognizerRequest(
          modelAsset: widget.modelAsset,
          modelBytes: widget.modelBytes,
        ),
      );
      if (!mounted) {
        recognizer.dispose();
        return;
      }
      _recognizer = recognizer;
    } catch (e) {
      _onError('Could not load the model: $e');
      return;
    }
    await _session.start();
  }

  void _onCameraStarted() {
    setState(() {
      _failed = false;
      _status = _steps[_stepIndex].label;
    });
  }

  void _onCameraStopped() {
    setState(() {
      _faceRect = null;
      _stableFrames = 0;
      _personUnsure = true;
      _strangerFrames = 0;
    });
  }

  void _onError(String message) {
    if (!mounted || _done) return;
    setState(() {
      _failed = true;
      _stableFrames = 0;
      _status = message;
    });
  }

  /// Whether this screen is the one the user sees. It isn't once Back was
  /// pressed, although it stays mounted until the transition ends; popping then
  /// would close the caller's screen instead.
  bool get _isCurrent => ModalRoute.of(context)?.isCurrent ?? true;

  bool _wantsFrame() {
    if (!mounted || _done) return false;
    if (_isCurrent) return true;
    // Nobody is watching who is in front of the camera meanwhile.
    _personUnsure = true;
    return false;
  }

  Future<void> _onFrame(AnalyzedFrame frame) async {
    if (!_wantsFrame()) return;

    final face = frame.face;
    setState(() {
      _failed = false;
      _faceRect = face?.boundingBox;
      _imageSize = frame.size;
      if (face == null) {
        _stableFrames = 0;
        _personUnsure = true;
        _status = 'Position your face in the frame';
        return;
      }
      // Maybe someone else stepped in: their pose has to settle from the start.
      if (face.trackingId != _trackingId) {
        _stableFrames = 0;
        _personUnsure = true;
      }
      _trackingId = face.trackingId;

      if (frame.faceWidthFraction < widget.config.minFaceWidthFraction) {
        _stableFrames = 0;
        _status = 'Move a bit closer';
        return;
      }
      final step = _steps[_stepIndex];
      if (step.matches(frame.yaw ?? 0, face.headEulerAngleX ?? 0)) {
        _stableFrames++;
        _status = 'Hold still — capturing ${step.poseName}';
      } else {
        _stableFrames = 0;
        _status = step.label;
      }
    });

    if (_isStranger(frame)) {
      setState(_startOver);
    } else if (face != null && _stableFrames >= _requiredStableFrames) {
      await _captureCurrentStep(frame, face.boundingBox);
    }
  }

  /// Whether someone other than the person being enrolled has held a front view.
  ///
  /// ML Kit may give the same person a new tracking id, and nothing published
  /// says how similar a turned face is to its front view. So a new id alone
  /// changes nothing, nobody is asked to do anything extra, and only front views
  /// are compared.
  bool _isStranger(AnalyzedFrame frame) {
    if (!_personUnsure || _collected.isEmpty) return false;
    final face = frame.face;
    if (face == null ||
        frame.faceWidthFraction < widget.config.minFaceWidthFraction ||
        !_allSteps.first.matches(frame.yaw ?? 0, face.headEulerAngleX ?? 0)) {
      _strangerFrames = 0;
      return false;
    }
    final image = frame.decode();
    if (image == null) return false;
    final similarity = FaceRecognitionUtil.cosineSimilarity(
      _recognizer!.embedFrame(image, face.boundingBox),
      _collected.first,
    );
    if (similarity >= min(_strangerSimilarity, widget.config.matchThreshold)) {
      _personUnsure = false;
      _strangerFrames = 0;
      return false;
    }
    // One poor frame proves nothing.
    return ++_strangerFrames >= _requiredStableFrames;
  }

  void _startOver() {
    _collected.clear();
    _photoImage = null;
    _stepIndex = 0;
    _stableFrames = 0;
    _personUnsure = false;
    _strangerFrames = 0;
    _status = _steps.first.label;
  }

  Future<void> _captureCurrentStep(AnalyzedFrame frame, Rect box) async {
    final image = frame.decode();
    if (image == null) {
      _onError('Unsupported camera frame format.');
      return;
    }
    _collected.add(_recognizer!.embedFrame(image, box));
    _photoImage ??= _photoCrop(image, box);
    _stableFrames = 0;

    setState(() => _flash = true);
    await Future<void>.delayed(const Duration(milliseconds: 350));
    if (!mounted) return;
    setState(() {
      _flash = false;
      if (_stepIndex + 1 < _steps.length) {
        _stepIndex++;
        _status = _steps[_stepIndex].label;
      } else {
        _done = true;
      }
    });
    if (_done) await _finish();
  }

  Future<void> _finish() async {
    await _session.release();
    if (!mounted) return;
    final photo = _photoImage;
    final result = EnrollmentResult(
      templates: List<List<double>>.of(_collected),
      photoJpg: photo == null ? null : img.encodeJpg(photo, quality: 90),
    );
    final route = ModalRoute.of(context);
    if (route == null || route.isCurrent) {
      Navigator.of(context).pop(result);
    } else if (route.isActive && route.settings is Page) {
      // Removing a page's route doesn't tell the app, which would bring the
      // page back at its next change.
      _leaveWhenCurrent = () => unawaited(_finish());
    } else if (route.isActive) {
      // A dialog or page of the host's is on top; leave that open.
      Navigator.of(context).removeRoute(route, result);
    }
  }

  /// A roomy (margin-padded) square crop around [box], resized for a thumbnail.
  /// Near an edge the square moves inwards, so the photo is never stretched.
  img.Image _photoCrop(img.Image frame, Rect box) {
    const scale = 1.5;
    final side = min(
      (max(box.width, box.height) * scale).round(),
      min(frame.width, frame.height),
    );
    final crop = img.copyCrop(
      frame,
      x: (box.center.dx - side / 2).round().clamp(0, frame.width - side),
      y: (box.center.dy - side / 2).round().clamp(0, frame.height - side),
      width: side,
      height: side,
    );
    return img.copyResize(crop, width: 240, height: 240);
  }

  @override
  void dispose() {
    _session.dispose();
    _recognizer?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = widget.accentColor ?? Theme.of(context).colorScheme.primary;
    final faceRect = _faceRect;
    return CameraScreenScaffold(
      title: widget.title,
      accent: accent,
      controller: _session.controller,
      failed: _failed || _done,
      overlay: faceRect == null
          ? null
          : FaceBoxPainter(
              rect: faceRect,
              imageSize: _imageSize,
              mirror: _session.previewMirrored,
              color: _flash ? Colors.green : accent,
            ),
      children: [
        if (_flash)
          const Positioned.fill(child: ColoredBox(color: Color(0x3300FF66))),
        Positioned(
          left: 0,
          right: 0,
          top: 12,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 0; i < _steps.length; i++)
                Container(
                  margin: const EdgeInsets.symmetric(horizontal: 4),
                  width: 14,
                  height: 14,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: i < _collected.length
                        ? Colors.green
                        : Colors.white24,
                    border: Border.all(color: Colors.white),
                  ),
                ),
            ],
          ),
        ),
        Positioned(
          left: 16,
          right: 16,
          bottom: 40,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!_done)
                Icon(
                  _steps[_stepIndex].icon,
                  color: Colors.white,
                  size: 40,
                  textDirection: TextDirection.ltr,
                ),
              const SizedBox(height: 8),
              StatusPill(
                '${_collected.length}/${_steps.length}  •  $_status',
                success: _done,
              ),
            ],
          ),
        ),
      ],
    );
  }
}
