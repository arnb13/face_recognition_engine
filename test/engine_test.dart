import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:flutter/painting.dart' show Rect;
import 'package:flutter_litert/flutter_litert.dart' show Interpreter;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// Records the input of each run and answers with [output].
class FakeInterpreter implements Interpreter {
  FakeInterpreter({List<double>? output, this.error})
    : output = output ?? List.generate(192, (i) => i.toDouble());

  final List<double> output;
  final Object? error;
  int runs = 0;
  int closes = 0;
  late List<double> input;

  @override
  void run(Object input, Object output) {
    runs++;
    if (error != null) throw error!;
    this.input = [
      for (final row in (input as List).single as List)
        for (final pixel in row as List) ...(pixel as List).cast<double>(),
    ];
    (output as List)[0] = this.output;
  }

  @override
  void close() => closes++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Red encodes x and green encodes y, so a crop shows where it came from.
img.Image gradient(int width, int height) {
  final image = img.Image(width: width, height: height);
  for (final p in image) {
    p.setRgb(p.x, p.y, 200);
  }
  return image;
}

CameraImage cameraImage(
  int width,
  int height,
  Uint8List bytes,
  int stride, {
  int raw = FaceRecognitionUtil.rawFormatNv21,
}) => CameraImage.fromPlatformInterface(
  CameraImageData(
    format: CameraImageFormat(ImageFormatGroup.unknown, raw: raw),
    width: width,
    height: height,
    planes: [CameraImagePlane(bytes: bytes, bytesPerRow: stride)],
  ),
);

List<int> rgb(img.Image image, int x, int y) {
  final p = image.getPixel(x, y);
  return [p.r.toInt(), p.g.toInt(), p.b.toInt()];
}

FaceProfile person(String id, List<List<double>> templates) =>
    FaceProfile(id: id, name: id, photoPath: '', templates: templates);

void main() {
  group('cropFace', () {
    test('a box inside the frame is cropped exactly as in 1.1.0', () {
      final random = Random(7);
      final frame = img.Image(width: 90, height: 70);
      for (final p in frame) {
        p.setRgb(random.nextInt(256), random.nextInt(256), random.nextInt(256));
      }
      for (int i = 0; i < 100; i++) {
        final left = random.nextDouble() * 60, top = random.nextDouble() * 40;
        final box = Rect.fromLTWH(
          left,
          top,
          0.5 + random.nextDouble() * (89 - left),
          0.5 + random.nextDouble() * (69 - top),
        );
        final x = box.left.toInt().clamp(0, frame.width - 1);
        final y = box.top.toInt().clamp(0, frame.height - 1);
        final expected = img.copyResize(
          img.copyCrop(
            frame,
            x: x,
            y: y,
            width: box.width.toInt().clamp(1, frame.width - x),
            height: box.height.toInt().clamp(1, frame.height - y),
          ),
          width: 112,
          height: 112,
        );
        expect(
          FaceRecognitionUtil.cropFace(frame, box).toUint8List(),
          expected.toUint8List(),
          reason: '$box',
        );
      }
    });

    test('a box partly off the left and top keeps only the visible part', () {
      final crop = FaceRecognitionUtil.cropFace(
        gradient(100, 100),
        const Rect.fromLTRB(-30, -20, 10, 40),
      );
      for (final p in crop) {
        expect(p.r, lessThan(10));
        expect(p.g, lessThan(40));
      }
    });

    test('a box partly off the right and bottom keeps the visible part', () {
      final crop = FaceRecognitionUtil.cropFace(
        gradient(100, 100),
        const Rect.fromLTRB(80, 70, 150, 160),
      );
      expect(rgb(crop, 0, 0), [80, 70, 200]);
      expect(rgb(crop, 111, 111), [99, 99, 200]);
    });

    for (final (name, box) in [
      ('left of the frame', const Rect.fromLTRB(-50, 10, -10, 40)),
      ('right of the frame', const Rect.fromLTRB(100, 10, 140, 40)),
      ('above the frame', const Rect.fromLTRB(10, -50, 40, 0)),
      ('below the frame', const Rect.fromLTRB(10, 120, 40, 150)),
      ('empty', const Rect.fromLTWH(10, 10, 0, 20)),
      ('inverted', const Rect.fromLTRB(40, 40, 10, 10)),
      ('NaN', const Rect.fromLTRB(double.nan, 10, 40, 40)),
      ('infinite', const Rect.fromLTRB(0, 0, double.infinity, 40)),
    ]) {
      test('a box that is $name throws ArgumentError', () {
        expect(
          () => FaceRecognitionUtil.cropFace(gradient(100, 100), box),
          throwsArgumentError,
        );
      });
    }
  });

  group('model input', () {
    test('images of another size are resized, not read out of bounds', () {
      for (final size in [40, 300]) {
        final image = gradient(size, size)..clear(img.ColorRgb8(255, 0, 255));
        final input = FaceRecognitionUtil.imageToByteListFloat32(image);
        for (int i = 0; i < input.length; i += 3) {
          expect(input.sublist(i, i + 3), [1, -1, 1]);
        }
      }
      final wide = gradient(224, 112);
      final input = FaceRecognitionUtil.imageToByteListFloat32(wide);
      expect(input[111 * 3] * 127.5 + 127.5, closeTo(222, 1.5));
    });

    test('grayscale images fill all three channels', () {
      final gray = img.Image(width: 112, height: 112, numChannels: 1);
      for (final p in gray) {
        p.r = 255;
      }
      expect(
        FaceRecognitionUtil.imageToByteListFloat32(gray),
        everyElement(1.0),
      );
    });

    test('16-bit images are scaled to the same range as 8-bit ones', () {
      final deep = img.Image(
        width: 112,
        height: 112,
        format: img.Format.uint16,
      );
      for (final p in deep) {
        p.setRgb(65535, 65535, 65535);
      }
      expect(
        FaceRecognitionUtil.imageToByteListFloat32(deep),
        everyElement(1.0),
      );
    });

    test('an image without pixels throws ArgumentError', () {
      expect(
        () => FaceRecognitionUtil.imageToByteListFloat32(img.Image.empty()),
        throwsArgumentError,
      );
    });
  });

  group('FaceRecognizer', () {
    test('embeds the cropped face', () {
      final fake = FakeInterpreter();
      final recognizer = FaceRecognizer.withInterpreter(fake);
      const box = Rect.fromLTWH(10, 20, 50, 60);
      final frame = gradient(100, 100);
      expect(recognizer.embedFrame(frame, box), fake.output);
      expect(
        fake.input,
        FaceRecognitionUtil.imageToByteListFloat32(
          FaceRecognitionUtil.cropFace(frame, box),
        ),
      );
    });

    test('throws StateError instead of using a closed interpreter', () {
      final fake = FakeInterpreter();
      final recognizer = FaceRecognizer.withInterpreter(fake);
      recognizer.dispose();
      recognizer.dispose();
      expect(fake.closes, 1);
      const box = Rect.fromLTWH(0, 0, 4, 4);
      expect(() => recognizer.embed(gradient(112, 112)), throwsStateError);
      expect(
        () => recognizer.embedFrame(gradient(9, 9), box),
        throwsStateError,
      );
      expect(
        () => recognizer.embedCameraImage(
          cameraImage(4, 4, Uint8List(24), 4),
          box,
        ),
        throwsStateError,
      );
      expect(fake.runs, 0);
    });

    test('a model with another output length is a StateError', () {
      final recognizer = FaceRecognizer.withInterpreter(
        FakeInterpreter(output: List.filled(128, 0.5)),
      );
      expect(
        () => recognizer.embed(gradient(112, 112)),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('192'),
          ),
        ),
      );
    });

    test('creation rejects an unsuitable model and closes it', () {
      for (final fake in [
        FakeInterpreter(output: List.filled(128, 0.5)),
        FakeInterpreter(error: ArgumentError('Output object shape mismatch')),
        FakeInterpreter(error: StateError('invoke failed')),
      ]) {
        expect(() => FaceRecognizer.checked(fake), throwsArgumentError);
        expect(fake.closes, 1);
      }
    });

    test('creation accepts a suitable model', () {
      final fake = FakeInterpreter();
      final recognizer = FaceRecognizer.checked(fake);
      expect(fake.closes, 0);
      expect(recognizer.embed(gradient(112, 112)), hasLength(192));
    });
  });

  group('identify', () {
    final recognizer = FaceRecognizer.withInterpreter(FakeInterpreter());

    test('a stranger has no profile but keeps the similarity', () {
      final result = recognizer.identify(
        [1, 1],
        [
          person('a', [
            [1, 0],
          ]),
        ],
      );
      expect(result.matched, isFalse);
      expect(result.profile, isNull);
      expect(result.similarity, closeTo(0.7071, 1e-3));
    });

    test('returns the closest profile at or above the threshold', () {
      final result = recognizer.identify(
        [1, 0],
        [
          person('near', [
            [1, 0.1],
          ]),
          person('exact', [
            [2, 0],
          ]),
        ],
        threshold: 1,
      );
      expect(result.matched, isTrue);
      expect(result.profile!.id, 'exact');
      expect(result.similarity, 1);
    });

    test('incomparable vectors never match nor hide a good match', () {
      const bad = <List<double>>[
        [],
        [0, 0],
        [1, 0, 0],
        [double.nan, 1],
        [double.infinity, 1],
        [1e200, 1e200],
      ];
      const good = [1.0, 0.0];
      for (final t in bad) {
        expect(FaceRecognitionUtil.cosineSimilarity(good, t), -1, reason: '$t');
        expect(FaceRecognitionUtil.cosineSimilarity(t, t.toList()), switch (t) {
          [1, 0, 0] => 1,
          _ => -1,
        });
        for (final threshold in [0.5, -1.0, -2.0]) {
          final none = recognizer.identify(good, [
            person('bad', [t]),
          ], threshold: threshold);
          expect(none.matched, isFalse, reason: '$t at $threshold');
          expect(none.profile, isNull);
        }
      }
      expect(FaceRecognitionUtil.bestSimilarity(good, [...bad, good]), 1);
      expect(FaceRecognitionUtil.bestSimilarity(good, [good, ...bad]), 1);
      final result = recognizer.identify(good, [
        person('bad', bad),
        person('good', [...bad, good]),
      ]);
      expect(result.profile!.id, 'good');
    });

    test('similarity never leaves [-1, 1] through rounding', () {
      final random = Random(3);
      for (int i = 0; i < 500; i++) {
        final v = List.generate(192, (_) => random.nextDouble() - 0.5);
        expect(
          FaceRecognitionUtil.cosineSimilarity(v, v),
          inInclusiveRange(-1, 1),
        );
      }
    });
  });

  group('NV21 decoding', () {
    /// Gray 100 everywhere, with V = 228 so that red is raised by 137.
    Uint8List nv21(int luma, int chroma) => Uint8List.fromList([
      ...List.filled(luma, 100),
      for (int i = 0; i < chroma; i++) i.isEven ? 228 : 128,
    ]);
    const reddish = [237, 30, 100];

    void expectReddish(CameraImage image) {
      final out = FaceRecognitionUtil.cameraImageToImage(image)!;
      for (final p in out) {
        expect(rgb(out, p.x, p.y), reddish, reason: '${p.x},${p.y}');
      }
    }

    test('reads each chroma pair for its own 2x2 block', () {
      final bytes = Uint8List.fromList([
        ...List.filled(8, 100),
        ...[228, 128, 128, 128],
      ]);
      final out = FaceRecognitionUtil.cameraImageToImage(
        cameraImage(4, 2, bytes, 4),
      )!;
      expect(rgb(out, 1, 1), reddish);
      expect(rgb(out, 2, 0), [100, 100, 100]);
    });

    test('honours padded rows, with or without the final padding', () {
      final bytes = nv21(8 * 4, 8 * 2);
      expectReddish(cameraImage(4, 4, bytes, 8));
      expectReddish(cameraImage(4, 4, bytes.sublist(0, 32 + 8 + 4), 8));
    });

    test('odd sizes with widened chroma rows', () {
      expectReddish(cameraImage(5, 3, nv21(15, 12), 5));
    });

    test('odd sizes with the last chroma pair and row dropped', () {
      expectReddish(cameraImage(5, 3, nv21(15, 4), 5));
      expectReddish(cameraImage(4, 3, nv21(12, 4), 4));
    });

    test('truncated or impossible frames give null', () {
      for (final image in [
        cameraImage(4, 4, nv21(16, 0), 4),
        cameraImage(4, 4, nv21(16, 3), 4),
        cameraImage(4, 4, nv21(10, 0), 4),
        cameraImage(4, 4, Uint8List(0), 4),
        cameraImage(4, 4, nv21(16, 8), 2),
        cameraImage(4, 4, nv21(16, 8), 0),
        cameraImage(0, 0, Uint8List(0), 0),
      ]) {
        expect(FaceRecognitionUtil.cameraImageToImage(image), isNull);
        expect(
          () => FaceRecognitionUtil.nv21ToImage(image),
          throwsArgumentError,
        );
      }
    });
  });

  test('truncated BGRA frames give null', () {
    CameraImage bgra(int length, int stride) => cameraImage(
      4,
      2,
      Uint8List(length),
      stride,
      raw: FaceRecognitionUtil.rawFormatBgra8888,
    );
    expect(FaceRecognitionUtil.cameraImageToImage(bgra(31, 16)), isNull);
    expect(FaceRecognitionUtil.cameraImageToImage(bgra(32, 8)), isNull);
    expect(
      () => FaceRecognitionUtil.bgra8888ToImage(bgra(31, 16)),
      throwsArgumentError,
    );
    // Only the last row may lack its padding.
    expect(FaceRecognitionUtil.cameraImageToImage(bgra(36, 20)), isNotNull);
  });

  test('embedCameraImage rejects a truncated frame', () {
    final recognizer = FaceRecognizer.withInterpreter(FakeInterpreter());
    expect(
      () => recognizer.embedCameraImage(
        cameraImage(4, 4, Uint8List(10), 4),
        const Rect.fromLTWH(0, 0, 2, 2),
      ),
      throwsUnsupportedError,
    );
  });

  group('RecognitionConfig.fromJson', () {
    test('wrong types fall back to the defaults', () {
      final defaults = const RecognitionConfig().toJson();
      for (final wrong in <Object?>['0.9', 'true', null, <int>[], {}]) {
        final config = RecognitionConfig.fromJson({
          for (final key in defaults.keys) key: wrong,
        });
        expect(config.toJson(), defaults, reason: '$wrong');
      }
    });

    test('out-of-range numbers fall back to the defaults', () {
      final defaults = const RecognitionConfig().toJson();
      final numeric = defaults.keys.where((k) => defaults[k] is num);
      for (final wrong in <num>[-5, 1 / 0, 0 / 0, -1 / 0]) {
        final config = RecognitionConfig.fromJson({
          for (final key in numeric) key: wrong,
        });
        expect(config.toJson(), defaults, reason: '$wrong');
      }
      final huge = RecognitionConfig.fromJson(
        jsonDecode('{"matchThreshold": 1e999, "enrollSamples": 1e999}')
            as Map<String, dynamic>,
      );
      expect(huge.toJson(), defaults);
    });

    test('valid values, including whole-number doubles, are kept', () {
      const config = RecognitionConfig(
        matchThreshold: 1,
        enrollSamples: 5,
        eyeClosedThreshold: 0,
        headTurnThreshold: 35,
        livenessTimeoutSec: 60,
        requireSmile: false,
      );
      final json = config.toJson()..['enrollSamples'] = 5.0;
      expect(RecognitionConfig.fromJson(json).toJson(), config.toJson());
    });
  });

  group('FaceProfile.fromJson', () {
    test('a missing or wrong id is a FormatException', () {
      expect(() => FaceProfile.fromJson({}), throwsFormatException);
      expect(() => FaceProfile.fromJson({'id': 7}), throwsFormatException);
    });

    test('keeps the usable parts of a damaged profile', () {
      final profile = FaceProfile.fromJson({
        'id': 'a',
        'name': 3,
        'photoPath': false,
        'templates': [
          [1, 2.5],
          ['x'],
          null,
          [double.infinity],
        ],
      });
      expect(profile.name, 'Unknown');
      expect(profile.photoPath, '');
      expect(profile.templates, [
        [1.0, 2.5],
      ]);
      expect(
        FaceProfile.fromJson({'id': 'a', 'templates': 'x'}).templates,
        isEmpty,
      );
    });
  });
}
