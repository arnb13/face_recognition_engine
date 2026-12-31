import 'dart:io';
import 'dart:math';

import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// Runs the native runtime with a real MobileFaceNet model. No model ships with
/// the package, so point FACE_MODEL_PATH at one:
///
///     FACE_MODEL_PATH=/path/to/mobilefacenet.tflite flutter test
void main() {
  final path = Platform.environment['FACE_MODEL_PATH'];
  final skip = path == null
      ? 'needs a real model: set FACE_MODEL_PATH to a MobileFaceNet .tflite'
      : false;

  /// Coloured noise: synthetic on purpose, never a real face.
  img.Image noise(int seed) {
    final random = Random(seed);
    final image = img.Image(width: 112, height: 112);
    for (final pixel in image) {
      pixel.setRgb(
        random.nextInt(256),
        random.nextInt(128),
        random.nextInt(64),
      );
    }
    return image;
  }

  test('a real model gives finite, repeatable embeddings', () async {
    final recognizer = await FaceRecognizer.create(
      modelBytes: File(path!).readAsBytesSync(),
    );
    addTearDown(recognizer.dispose);
    final a = recognizer.embed(noise(1));
    expect(a, hasLength(recognizer.embeddingLength));
    expect(a.every((v) => v.isFinite), isTrue);
    expect(recognizer.embed(noise(1)), a);
    expect(recognizer.embed(noise(2)), isNot(a));
  }, skip: skip);
}
