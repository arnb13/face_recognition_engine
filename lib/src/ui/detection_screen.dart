import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:material_ui/material_ui.dart';

import '../face_profile.dart';
import '../face_recognizer.dart';
import '../recognition_config.dart';
import '../spoof_detector.dart';
import 'face_camera_session.dart';
import 'face_overlay_painter.dart';
import 'results.dart';
import 'screen_scaffold.dart';

/// Full-screen live recognition with liveness / anti-spoofing gating.
///
/// Streams frames, runs the configured liveness challenges (blink / head-turn /
/// smile, optionally randomized) and the optional passive spoof model, then
/// matches the live face against [candidates]. Pops with a [DetectionResult] on
/// a confirmed match, or null if cancelled / liveness failed. Prefer launching
/// it via `FaceRecognitionKit.detect`.
///
/// Being popped is how it returns, so push it on a route: as the only page of an
/// app it would leave nothing on screen.
class DetectionScreen extends StatefulWidget {
  /// The enrolled people to match against.
  final List<FaceProfile> candidates;

  /// Thresholds, liveness challenges and the passive spoof gate.
  final RecognitionConfig config;

  /// Asset key of the MobileFaceNet model (declared in your app's pubspec), or
  /// supply [modelBytes] instead. One of the two is required.
  final String? modelAsset;

  /// The MobileFaceNet model's bytes. Takes precedence over [modelAsset].
  final Uint8List? modelBytes;

  /// Asset key of the passive anti-spoofing model, used when
  /// `config.passiveSpoofEnabled` is true.
  final String? spoofModelAsset;

  /// Title shown in the app bar.
  final String title;

  /// Colour of the title, icons and face box. Defaults to the `material_ui`
  /// theme's primary colour, so pass it when your app uses another theme.
  final Color? accentColor;

  /// Creates the live recognition screen.
  const DetectionScreen({
    super.key,
    required this.candidates,
    this.config = const RecognitionConfig(),
    this.modelAsset,
    this.modelBytes,
    this.spoofModelAsset,
    this.title = 'Live Recognition',
    this.accentColor,
  });

  @override
  State<DetectionScreen> createState() => _DetectionScreenState();
}

class _DetectionScreenState extends State<DetectionScreen> {
  /// Frames without a face after which a passed liveness check is dropped. A
  /// detector misses the odd frame, so one miss is not proof anyone left.
  static const int _maxMissedFrames = 5;

  late final RecognitionConfig _cfg = widget.config;
  late final FaceCameraSession _session = FaceCameraSession(
    onFrame: _onFrame,
    wantsFrame: _wantsFrame,
    onStarted: _onCameraStarted,
    onStopped: _onCameraStopped,
    onError: _onError,
  );

  // Below the localizations fallback, so the dialog can be opened from it.
  final GlobalKey _bodyKey = GlobalKey();

  FaceRecognizer? _recognizer;
  SpoofDetector? _spoofDetector;
  bool _spoofModelMissing = false;

  // Active challenges for the current attempt (re-picked on each retry).
  bool _requireBlink = false;
  bool _requireHeadTurn = false;
  bool _requireSmile = false;

  // Liveness state. It belongs to one tracked face: see [_followFace].
  bool _livenessPassed = false;
  bool _livenessFailed = false;
  bool _blinkDone = false;
  bool _headTurnDone = false;
  bool _smileDone = false;
  bool _eyeOpenSeen = false;
  bool _eyeCloseSeen = false;
  bool _headStraightSeen = false;
  bool _neutralMouthSeen = false;
  DateTime? _livenessStart;
  int? _trackingId;
  int _missedFrames = 0;

  bool _matched = false;
  bool _failed = false;

  /// An error that arrived while the failure dialog was up, shown on Retry.
  String? _heldError;
  String _status = 'Initializing camera...';

  Rect? _faceRect;
  Size _imageSize = Size.zero;

  @override
  void initState() {
    super.initState();
    _startAttempt();
    unawaited(_init());
  }

  Future<void> _init() async {
    if (widget.candidates.isEmpty) {
      _failed = true;
      _status = 'No candidates provided.';
      return;
    }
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

      if (_cfg.passiveSpoofEnabled) await _loadSpoofDetector();
    } catch (e) {
      _onError('Could not load the model: $e');
      return;
    }
    if (mounted) await _session.start();
  }

  Future<void> _loadSpoofDetector() async {
    final asset = widget.spoofModelAsset;
    if (asset == null) {
      _spoofModelMissing = true;
      return;
    }
    final detector = createSpoofDetector(asset);
    await detector.load();
    if (!mounted) {
      detector.dispose();
    } else if (detector.isAvailable) {
      _spoofDetector = detector;
    } else {
      _spoofModelMissing = true;
    }
  }

  // ---- Camera ------------------------------------------------------------

  void _onCameraStarted() {
    setState(() {
      _failed = false;
      _heldError = null;
      _status = _idleStatus;
    });
  }

  void _onCameraStopped() {
    // Whoever is there when the app comes back has to prove liveness again.
    setState(() {
      _faceRect = null;
      if (!_livenessFailed) _startAttempt();
    });
  }

  void _onError(String message) {
    if (!mounted || _matched) return;
    if (_livenessFailed) {
      _heldError = message;
      return;
    }
    setState(() {
      _failed = true;
      _status = message;
    });
  }

  /// Whether this screen is the one the user sees. It isn't once Back was
  /// pressed, although it stays mounted until the transition ends; popping then
  /// would close the caller's screen instead.
  bool get _isCurrent => ModalRoute.of(context)?.isCurrent ?? true;

  bool _wantsFrame() {
    if (!mounted || _matched || _livenessFailed) return false;
    if (_isCurrent) return true;
    // Nobody can follow the prompt under another route.
    _livenessStart = null;
    return false;
  }

  Future<void> _onFrame(AnalyzedFrame frame) async {
    if (!_wantsFrame()) return;

    final face = frame.face;
    setState(() {
      _failed = false;
      _faceRect = face?.boundingBox;
      _imageSize = frame.size;
      _followFace(face);
      if (face == null) _status = _idleStatus;
    });

    if (!_livenessPassed) {
      if (_livenessTimedOut) {
        unawaited(_onLivenessFailed());
        return;
      }
      if (face != null) _updateLiveness(face, frame.yaw);
    }
    if (_livenessPassed && face != null) await _matchFace(frame, face);
  }

  // ---- Liveness ----------------------------------------------------------

  /// Selects the active liveness challenge(s) for a new attempt and clears all
  /// progress. With randomization on and more than one in the pool, exactly one
  /// is chosen at random so a pre-recorded attack can't anticipate the prompt.
  void _startAttempt() {
    _requireBlink = _cfg.requireBlink;
    _requireHeadTurn = _cfg.requireHeadTurn;
    _requireSmile = _cfg.requireSmile;
    final enabled = [_requireBlink, _requireHeadTurn, _requireSmile];
    if (_cfg.randomizeLiveness && enabled.where((on) => on).length > 1) {
      final pool = [
        for (var i = 0; i < enabled.length; i++)
          if (enabled[i]) i,
      ];
      final pick = pool[Random().nextInt(pool.length)];
      _requireBlink = pick == 0;
      _requireHeadTurn = pick == 1;
      _requireSmile = pick == 2;
    }
    _livenessStart = null;
    _missedFrames = 0;
    _clearProgress();
  }

  void _clearProgress() {
    _blinkDone = false;
    _headTurnDone = false;
    _smileDone = false;
    _eyeOpenSeen = false;
    _eyeCloseSeen = false;
    _headStraightSeen = false;
    _neutralMouthSeen = false;
    _livenessPassed =
        !_cfg.livenessEnabled ||
        (!_requireBlink && !_requireHeadTurn && !_requireSmile);
  }

  /// Ties liveness to one face, so nobody can pass the check and then hold up
  /// someone else's photo to be matched.
  void _followFace(Face? face) {
    if (face == null) {
      if (++_missedFrames == _maxMissedFrames) _restartFor(null);
      return;
    }
    _missedFrames = 0;
    final id = face.trackingId;
    if (id != null && id != _trackingId) {
      _restartFor(id);
    }
    _trackingId = id ?? _trackingId;
    // The clock starts when someone is there to follow the prompt.
    _livenessStart ??= DateTime.now();
  }

  void _restartFor(int? trackingId) {
    _trackingId = trackingId;
    if (_livenessPassed) {
      _startAttempt();
    } else {
      // The clock keeps running, or swapping faces would buy endless time.
      _clearProgress();
    }
  }

  bool get _livenessTimedOut {
    final start = _livenessStart;
    return start != null &&
        DateTime.now().difference(start).inSeconds >= _cfg.livenessTimeoutSec;
  }

  void _updateLiveness(Face face, double? yaw) {
    if (_requireBlink && !_blinkDone) {
      final left = face.leftEyeOpenProbability;
      final right = face.rightEyeOpenProbability;
      if (left != null && right != null) {
        final openProb = (left + right) / 2;
        if (openProb >= _cfg.eyeOpenThreshold) {
          if (_eyeCloseSeen) {
            _blinkDone = true;
          } else {
            _eyeOpenSeen = true;
          }
        } else if (openProb <= _cfg.eyeClosedThreshold && _eyeOpenSeen) {
          _eyeCloseSeen = true;
        }
      }
    }

    // A turn and a smile both have to be seen happening: a still photo of a
    // smiling person would pass a check on a single frame. Starting from half
    // the threshold keeps noise around it from looking like a change.
    if (_requireHeadTurn && !_headTurnDone && yaw != null) {
      if (yaw.abs() < _cfg.headTurnThreshold / 2) {
        _headStraightSeen = true;
      } else if (yaw.abs() >= _cfg.headTurnThreshold && _headStraightSeen) {
        _headTurnDone = true;
      }
    }

    final smile = face.smilingProbability;
    if (_requireSmile && !_smileDone && smile != null) {
      if (smile < _cfg.smileThreshold / 2) {
        _neutralMouthSeen = true;
      } else if (smile >= _cfg.smileThreshold && _neutralMouthSeen) {
        _smileDone = true;
      }
    }

    setState(() {
      _livenessPassed =
          (!_requireBlink || _blinkDone) &&
          (!_requireHeadTurn || _headTurnDone) &&
          (!_requireSmile || _smileDone);
      _status = _livenessPassed
          ? 'Liveness OK — hold still...'
          : _livenessHint(hasFace: true);
    });
  }

  String get _idleStatus =>
      _livenessPassed ? 'Scanning...' : _livenessHint(hasFace: false);

  String _livenessHint({required bool hasFace}) {
    if (_requireBlink && !_blinkDone) return 'Blink your eyes';
    if (_requireHeadTurn && !_headTurnDone) {
      return hasFace && !_headStraightSeen
          ? 'Look straight ahead'
          : 'Slowly turn your head';
    }
    if (_requireSmile && !_smileDone) {
      return hasFace && !_neutralMouthSeen
          ? 'Relax your face, then smile'
          : 'Please smile';
    }
    return 'Hold still...';
  }

  Future<void> _onLivenessFailed() async {
    setState(() {
      _livenessFailed = true;
      _status = 'Liveness check failed';
    });
    final retry = await showDialog<bool>(
      context: _bodyKey.currentContext!,
      barrierDismissible: false,
      builder: (ctx) => MaterialLocalizationsFallback(
        child: AlertDialog(
          scrollable: true,
          icon: const Icon(Icons.gpp_bad, color: Colors.red, size: 40),
          title: const Text('Liveness Failed'),
          content: const Text(
            'Could not confirm a live person in time. Please try again and '
            'follow the on-screen prompts.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Close'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    // The system Back button closes the dialog too, with null.
    if (retry != true) {
      await _leave(null);
      return;
    }
    setState(() {
      _livenessFailed = false;
      _startAttempt();
      _failed = _heldError != null;
      _status = _heldError ?? _idleStatus;
    });
  }

  // ---- Matching ----------------------------------------------------------

  Future<void> _matchFace(AnalyzedFrame frame, Face face) async {
    if (frame.faceWidthFraction < _cfg.minFaceWidthFraction) {
      setState(() => _status = 'Move a bit closer');
      return;
    }

    final image = frame.decode();
    if (image == null) {
      _onError('Unsupported camera frame format.');
      return;
    }

    final box = face.boundingBox;
    final live = _spoofDetector?.liveProbability(image, box);
    if (live != null && live < _cfg.spoofLiveThreshold) {
      setState(
        () => _status =
            'Spoof suspected (${(live * 100).toStringAsFixed(0)}% live)',
      );
      return;
    }

    final recognizer = _recognizer!;
    final result = recognizer.identify(
      recognizer.embedFrame(image, box),
      widget.candidates,
      threshold: _cfg.matchThreshold,
    );
    final profile = result.profile;
    final percent = (result.similarity * 100).toStringAsFixed(1);
    if (!result.matched || profile == null) {
      setState(() => _status = 'Unknown (best $percent%)');
      return;
    }

    setState(() {
      _matched = true;
      _status = '${profile.name} ($percent%)';
    });
    await _leave(
      DetectionResult(profile: profile, similarity: result.similarity),
    );
  }

  Future<void> _leave(DetectionResult? result) async {
    await _session.release();
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route == null || route.isCurrent) {
      Navigator.of(context).pop(result);
    } else if (route.isActive) {
      // A dialog or page of the host's is on top; leave that open.
      Navigator.of(context).removeRoute(route, result);
    }
  }

  @override
  void dispose() {
    _session.dispose();
    _recognizer?.dispose();
    _spoofDetector?.dispose();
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
      failed: _failed || _matched || _livenessFailed,
      overlay: faceRect == null
          ? null
          : FaceBoxPainter(
              rect: faceRect,
              imageSize: _imageSize,
              mirror: _session.previewMirrored,
              color: _matched ? Colors.green : accent,
            ),
      children: [
        SizedBox.shrink(key: _bodyKey),
        if (_spoofModelMissing)
          Positioned(
            left: 12,
            right: 12,
            top: 12,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.orange.shade800,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                'Anti-spoof model not found — passive check skipped.',
                style: TextStyle(color: Colors.white, fontSize: 12),
              ),
            ),
          ),
        Positioned(
          left: 16,
          right: 16,
          bottom: 40,
          child: Center(child: StatusPill(_status, success: _matched)),
        ),
      ],
    );
  }
}
