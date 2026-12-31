import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:image/image.dart' as img;
import 'package:flutter_litert/flutter_litert.dart';

import 'face_profile.dart';
import 'face_recognition_util.dart';
import 'recognition_config.dart';

/// Outcome of matching a probe embedding against a set of enrolled profiles.
class RecognitionResult {
  /// The best-matching profile, or null when [matched] is false.
  final FaceProfile? profile;

  /// Cosine similarity of the closest profile, in `[-1, 1]`, whether or not it
  /// met the threshold. -1 when no profile could be compared.
  final double similarity;

  /// Whether [similarity] met the threshold in use.
  final bool matched;

  /// Creates a result; normally obtained from [FaceRecognizer.identify].
  const RecognitionResult({
    required this.profile,
    required this.similarity,
    required this.matched,
  });

  /// A result representing "no match".
  static const RecognitionResult none = RecognitionResult(
    profile: null,
    similarity: -1,
    matched: false,
  );
}

/// High-level face recognition engine.
///
/// Wraps the MobileFaceNet TFLite interpreter and exposes the operations an app
/// needs: turn a camera frame + face rectangle into an embedding, and identify
/// an embedding against enrolled [FaceProfile]s. Face *detection* (finding the
/// rectangle) is left to your app — typically via `google_mlkit_face_detection`
/// — so this package stays detector-agnostic.
///
/// ```dart
/// // One of modelAsset / modelBytes is required — no model is bundled.
/// final recognizer =
///     await FaceRecognizer.create(modelAsset: 'assets/mobilefacenet.tflite');
/// final probe = recognizer.embedFrame(rgbFrame, faceRect);
/// final result = recognizer.identify(probe, profiles);
/// if (result.matched) print('Welcome ${result.profile!.name}');
/// recognizer.dispose();
/// ```
///
/// Call [dispose] when done to release native resources.
class FaceRecognizer {
  final Interpreter _interpreter;

  /// Active configuration (thresholds, etc.). Mutable so apps can swap it.
  RecognitionConfig config;

  bool _disposed = false;

  FaceRecognizer._(this._interpreter, this.config);

  /// Wraps an already-loaded [interpreter], so tests can supply a fake one.
  ///
  /// The recognizer takes ownership: [dispose] closes [interpreter].
  @visibleForTesting
  FaceRecognizer.withInterpreter(
    Interpreter interpreter, {
    RecognitionConfig config = const RecognitionConfig(),
  }) : this._(interpreter, config);

  /// Creates and initialises a recognizer.
  ///
  /// No model is bundled with the package — you must supply a MobileFaceNet
  /// (112×112 → 192-d) `.tflite` via either [modelAsset] (an asset key declared
  /// in your app's `pubspec.yaml`) or [modelBytes] (e.g. downloaded at runtime).
  /// [modelBytes] takes precedence.
  ///
  /// Throws [ArgumentError] if neither is given, or if the model does not turn a
  /// 112×112 RGB float input into 192 floats. That is checked by running it once
  /// on a blank image.
  static Future<FaceRecognizer> create({
    RecognitionConfig config = const RecognitionConfig(),
    String? modelAsset,
    Uint8List? modelBytes,
    InterpreterOptions? options,
  }) async {
    if (modelBytes == null && modelAsset == null) {
      throw ArgumentError(
        'Provide either modelAsset or modelBytes — no model is bundled.',
      );
    }
    final interpreter = modelBytes != null
        ? Interpreter.fromBuffer(modelBytes, options: options)
        : await Interpreter.fromAsset(modelAsset!, options: options);
    return FaceRecognizer.checked(interpreter, config: config);
  }

  /// Like [FaceRecognizer.withInterpreter], but first runs the model once, and
  /// closes it and throws [ArgumentError] if it is unsuitable, as [create] does.
  @visibleForTesting
  factory FaceRecognizer.checked(
    Interpreter interpreter, {
    RecognitionConfig config = const RecognitionConfig(),
  }) {
    try {
      // Running the model, rather than comparing declared shapes, accepts
      // models with dynamic or resizable inputs.
      FaceRecognitionUtil.embed(
        interpreter,
        img.Image(
          width: FaceRecognitionUtil.faceSize,
          height: FaceRecognitionUtil.faceSize,
        ),
      );
    } catch (e) {
      interpreter.close();
      throw ArgumentError('Unsuitable face recognition model: $e');
    }
    return FaceRecognizer._(interpreter, config);
  }

  /// Length of the embedding vectors this engine produces.
  int get embeddingLength => FaceRecognitionUtil.embeddingLength;

  /// Embeds an already-cropped face image.
  ///
  /// It should be 112×112, as [FaceRecognitionUtil.cropFace] returns; any other
  /// size is resized to that first.
  ///
  /// Throws [StateError] after [dispose].
  List<double> embed(img.Image faceImage) {
    _checkNotDisposed();
    return FaceRecognitionUtil.embed(_interpreter, faceImage);
  }

  /// Crops [box] out of [frame], resizes to the model input, and embeds it.
  ///
  /// [box] must be in the coordinates of [frame], which must be upright. Camera
  /// previews are often rotated or mirrored, so map your detector's box first.
  /// Only the part of [box] inside [frame] is used. Throws [ArgumentError] if
  /// there is none, and [StateError] after [dispose].
  List<double> embedFrame(img.Image frame, Rect box) {
    _checkNotDisposed();
    final crop = FaceRecognitionUtil.cropFace(frame, box);
    return embed(crop);
  }

  /// Convenience: decode a streamed [CameraImage], crop [box] and embed it.
  ///
  /// Handles the two formats the bundled screens stream — NV21 (Android) and
  /// BGRA8888 (iOS) — and throws [UnsupportedError] for anything else, or for a
  /// truncated frame, rather than embedding mis-decoded pixels.
  ///
  /// Note: [box] must be expressed in the camera image's coordinate space (not
  /// the rotated/preview space). If the frame needs rotating first, decode and
  /// rotate it yourself and use [embedFrame].
  List<double> embedCameraImage(CameraImage image, Rect box) {
    _checkNotDisposed();
    final frame = FaceRecognitionUtil.cameraImageToImage(image);
    if (frame == null) {
      throw UnsupportedError(
        'Unsupported or truncated camera frame (raw ${image.format.raw}). Decode '
        'the frame yourself and call embedFrame instead.',
      );
    }
    return embedFrame(frame, box);
  }

  /// Identifies [probe] against [profiles], returning the best match.
  ///
  /// Uses [threshold] if given, otherwise `config.matchThreshold`. When nobody
  /// meets it, the result has no profile but still reports the best similarity.
  RecognitionResult identify(
    List<double> probe,
    List<FaceProfile> profiles, {
    double? threshold,
  }) {
    final t = threshold ?? config.matchThreshold;
    FaceProfile? best;
    double bestSim = -1;
    for (final p in profiles) {
      final s = FaceRecognitionUtil.bestSimilarity(probe, p.templates);
      if (s > bestSim) {
        bestSim = s;
        best = p;
      }
    }
    if (best == null) return RecognitionResult.none;
    final matched = bestSim >= t;
    return RecognitionResult(
      profile: matched ? best : null,
      similarity: bestSim,
      matched: matched,
    );
  }

  void _checkNotDisposed() {
    if (_disposed) {
      throw StateError('This FaceRecognizer has been disposed.');
    }
  }

  /// Releases the native interpreter. The instance cannot embed afterwards.
  /// Calling this more than once has no further effect.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _interpreter.close();
  }
}
