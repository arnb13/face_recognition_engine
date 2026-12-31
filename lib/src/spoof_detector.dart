import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:image/image.dart' as img;
import 'package:flutter_litert/flutter_litert.dart';

/// Passive (single-frame) texture/CNN anti-spoofing detector.
///
/// Loads a TFLite classifier that scores a face crop as live vs. spoof (print /
/// screen-replay / mask) from one frame, with no user action.
///
/// ── Bring your own model ───────────────────────────────────────────────────
/// No model is bundled with this package. A good open option is a MiniFASNet
/// from the "Silent-Face-Anti-Spoofing" project converted to `.tflite`. Add the
/// file to **your app's** assets, declare it in your app `pubspec.yaml`, and
/// pass its key as [modelAsset]. The model-specific knobs below (input size,
/// normalization, output layout, the "live" class index) all depend on the
/// model you ship — the defaults match the size and classes of a common
/// 80×80 / 3-class (print, live, replay) MiniFASNet export. Check the input your
/// model was trained on too: this class always feeds RGB, by default in the
/// range 0 to 1, whereas the original project trains on BGR from 0 to 255.
///
/// The detector fails *open*: if the model is missing or unsuitable, or
/// inference fails, [liveProbability] returns `null` and the caller skips the
/// spoof gate so the app keeps working. Tighten this to fail-closed once you trust your model.
class SpoofDetector {
  /// Asset key of the model to load (in the consuming app's assets, or a
  /// `packages/<pkg>/...` key). There is no default — anti-spoofing is opt-in.
  final String modelAsset;

  /// Square input resolution the model expects (MiniFASNet = 80).
  final int inputSize;

  /// How much to expand the face box (about its centre) before cropping, so the
  /// model also sees bezels/paper edges — strong spoof cues. 1.0 = tight.
  final double cropScale;

  /// Number of output classes (2 = live/spoof, 3 = print/live/replay).
  final int numClasses;

  /// Index of the "live/real" class within the output vector. Ignored when
  /// [numClasses] is 1.
  final int liveIndex;

  /// Whether to apply softmax to the raw outputs before reading [liveIndex].
  /// Set false if your model already outputs probabilities.
  final bool applySoftmax;

  /// Per-channel input normalization: `value = pixel / 255 * scale - shift`.
  /// Defaults give the range 0 to 1. For -1 to 1 use scale 2, shift 1.
  final double normScale;

  /// Subtracted after scaling; see [normScale].
  final double normShift;

  /// Creates a detector. Call [load] before using it.
  SpoofDetector({
    required this.modelAsset,
    this.inputSize = 80,
    this.cropScale = 2.7,
    this.numClasses = 3,
    this.liveIndex = 1,
    this.applySoftmax = true,
    this.normScale = 1.0,
    this.normShift = 0.0,
  });

  /// Creates a detector that already holds [interpreter], so tests can supply
  /// a fake one. [dispose] closes [interpreter].
  @visibleForTesting
  SpoofDetector.withInterpreter(
    Interpreter interpreter, {
    this.modelAsset = '',
    this.inputSize = 80,
    this.cropScale = 2.7,
    this.numClasses = 3,
    this.liveIndex = 1,
    this.applySoftmax = true,
    this.normScale = 1.0,
    this.normShift = 0.0,
  }) : _interpreter = interpreter,
       _loaded = true;

  /// Replaces `Interpreter.fromAsset` in [load], so tests can supply a fake.
  @visibleForTesting
  Future<Interpreter> Function(String asset) interpreterLoader =
      Interpreter.fromAsset;

  Interpreter? _interpreter;
  bool _loaded = false;
  bool _disposed = false;
  Future<void>? _loading;

  /// Why the last [load] failed, or null.
  String? loadError;

  /// Whether a usable model is loaded.
  bool get isAvailable => _loaded;

  /// Attempts to load the model. Never throws — inspect [isAvailable] /
  /// [loadError] afterwards.
  ///
  /// The model is run once on a blank image, so one that does not fit
  /// [inputSize] and [numClasses] is reported here. Does nothing when a model is
  /// already loaded; a failed load can be retried. Fails after [dispose].
  Future<void> load() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _load().whenComplete(() => _loading = null);
  }

  Future<void> _load() async {
    Interpreter? interpreter;
    try {
      _checkNotDisposed();
      if (!_hasValidLiveIndex) {
        throw RangeError.range(liveIndex, 0, numClasses - 1, 'liveIndex');
      }
      interpreter = await interpreterLoader(modelAsset);
      _checkNotDisposed();
      _run(interpreter, img.Image(width: inputSize, height: inputSize));
      _interpreter = interpreter;
      _loaded = true;
      loadError = null;
    } catch (e) {
      interpreter?.close();
      loadError = e.toString();
    }
  }

  /// A model with one output has only one possible live score.
  int get _index => numClasses == 1 ? 0 : liveIndex;

  bool get _hasValidLiveIndex => _index >= 0 && _index < numClasses;

  void _checkNotDisposed() {
    if (_disposed) {
      throw StateError('This SpoofDetector has been disposed.');
    }
  }

  /// Returns the model's estimated probability the face is a live person, in
  /// `[0, 1]`. Returns `null` when the model is unavailable, inference fails or
  /// yields non-finite scores, or [faceBox] does not overlap [frame],
  /// signalling the caller to skip the spoof gate. Throws [StateError] after
  /// [dispose].
  ///
  /// [frame] is the upright RGB frame; [faceBox] is the face rectangle in that
  /// frame's coordinate space.
  double? liveProbability(img.Image frame, Rect faceBox) {
    _checkNotDisposed();
    final interpreter = _interpreter;
    if (interpreter == null || !_loaded || !_hasValidLiveIndex) return null;
    try {
      final img.Image? crop = _marginCrop(frame, faceBox, cropScale);
      if (crop == null) return null;
      final raw = _run(
        interpreter,
        img.copyResize(crop, width: inputSize, height: inputSize),
      );
      if (raw.any((s) => !s.isFinite)) return null;
      // Softmax over one score is always 1; its counterpart is the sigmoid.
      final scores = !applySoftmax
          ? raw
          : numClasses == 1
          ? [1 / (1 + exp(-raw[0]))]
          : _softmax(raw);
      return scores[_index].clamp(0.0, 1.0);
    } catch (_) {
      return null;
    }
  }

  /// Returns the raw outputs for an [inputSize]-square image. Throws if the
  /// model does not fit.
  List<double> _run(Interpreter interpreter, img.Image image) {
    final output = List.generate(1, (_) => List.filled(numClasses, 0.0));
    interpreter.run(_toInputTensor(image), output);
    if (output[0].length != numClasses) {
      throw StateError(
        'Expected $numClasses scores but the model gave ${output[0].length}.',
      );
    }
    return output[0];
  }

  /// Crops the part of [box], expanded by [scale] about its centre, that lies
  /// inside [frame]. Null when [box] itself does not overlap [frame].
  img.Image? _marginCrop(img.Image frame, Rect box, double scale) {
    if (!box.isFinite ||
        box.isEmpty ||
        box.right <= 0 ||
        box.bottom <= 0 ||
        box.left >= frame.width ||
        box.top >= frame.height) {
      return null;
    }
    final double cx = box.left + box.width / 2;
    final double cy = box.top + box.height / 2;
    final double side = max(box.width, box.height) * scale;

    final int left = (cx - side / 2).round();
    final int top = (cy - side / 2).round();
    final int x = left.clamp(0, frame.width - 1);
    final int y = top.clamp(0, frame.height - 1);
    final int w = (left + side.round() - x).clamp(1, frame.width - x);
    final int h = (top + side.round() - y).clamp(1, frame.height - y);

    return img.copyCrop(frame, x: x, y: y, width: w, height: h);
  }

  /// Builds the `[1, inputSize, inputSize, 3]` float input tensor (NHWC).
  Object _toInputTensor(img.Image image) {
    if (!image.hasPalette && image.format != img.Format.uint8) {
      image = image.convert(format: img.Format.uint8);
    }
    final bool gray = image.numChannels < 3;
    final buffer = Float32List(1 * inputSize * inputSize * 3);
    int i = 0;
    for (int y = 0; y < inputSize; y++) {
      for (int x = 0; x < inputSize; x++) {
        final p = image.getPixel(x, y);
        buffer[i++] = p.r / 255.0 * normScale - normShift;
        buffer[i++] = (gray ? p.r : p.g) / 255.0 * normScale - normShift;
        buffer[i++] = (gray ? p.r : p.b) / 255.0 * normScale - normShift;
      }
    }
    return buffer.reshape([1, inputSize, inputSize, 3]);
  }

  List<double> _softmax(List<double> logits) {
    final double m = logits.reduce(max);
    double sum = 0;
    final exps = List<double>.filled(logits.length, 0);
    for (int i = 0; i < logits.length; i++) {
      exps[i] = exp(logits[i] - m);
      sum += exps[i];
    }
    for (int i = 0; i < exps.length; i++) {
      exps[i] /= sum;
    }
    return exps;
  }

  /// Releases the native interpreter; the detector cannot be used again.
  /// Calling this more than once has no further effect.
  void dispose() {
    _disposed = true;
    _interpreter?.close();
    _interpreter = null;
    _loaded = false;
  }
}
