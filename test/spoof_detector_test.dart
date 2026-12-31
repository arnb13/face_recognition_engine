import 'dart:async';

import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:flutter/painting.dart' show Rect;
import 'package:flutter_litert/flutter_litert.dart' show Interpreter;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

class FakeInterpreter implements Interpreter {
  FakeInterpreter([this.scores = const [0, 5, 0]]);

  final List<double> scores;
  int closes = 0;
  late List<List<double>> pixels;

  @override
  void run(Object input, Object output) {
    if (closes > 0) throw StateError('used after close');
    pixels = [
      for (final row in (input as List).single as List)
        for (final pixel in row as List) (pixel as List).cast<double>(),
    ];
    (output as List)[0] = scores;
  }

  @override
  void close() => closes++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const box = Rect.fromLTWH(40, 40, 20, 20);
  final frame = img.Image(width: 100, height: 100);
  for (final p in frame) {
    p.setRgb(p.x, p.y, 200);
  }

  test('gives the softmax probability of the live class', () {
    final live = SpoofDetector.withInterpreter(
      FakeInterpreter(),
    ).liveProbability(frame, box);
    expect(live, closeTo(0.9867, 1e-3));
  });

  test('non-finite scores give null, not a verdict', () {
    for (final bad in [double.nan, double.infinity, double.negativeInfinity]) {
      for (final softmax in [true, false]) {
        for (final scores in [
          [bad, 5.0, 0.0],
          [0.0, bad, 0.0],
        ]) {
          final detector = SpoofDetector.withInterpreter(
            FakeInterpreter(scores),
            applySoftmax: softmax,
          );
          expect(detector.liveProbability(frame, box), isNull);
        }
      }
    }
  });

  test('a margin beyond the left and top edges is cut off, not shifted', () {
    final fake = FakeInterpreter();
    // Centre (10, 10), expanded to 54 px: only 0..37 is inside the frame.
    SpoofDetector.withInterpreter(
      fake,
    ).liveProbability(frame, const Rect.fromLTWH(0, 0, 20, 20));
    for (final p in fake.pixels) {
      expect(p[0] * 255, lessThan(37.5));
      expect(p[1] * 255, lessThan(37.5));
    }
  });

  test('a margin inside the frame is cropped as in 1.1.0', () {
    final fake = FakeInterpreter();
    SpoofDetector.withInterpreter(fake).liveProbability(frame, box);
    final xs = fake.pixels.map((p) => (p[0] * 255).round());
    // 54 px around the centre (50, 50).
    expect(xs.first, 23);
    expect(xs.last, 76);
  });

  test('a grayscale frame fills all three channels', () {
    final gray = img.Image(width: 100, height: 100, numChannels: 1);
    for (final p in gray) {
      p.r = 255;
    }
    final fake = FakeInterpreter();
    SpoofDetector.withInterpreter(fake).liveProbability(gray, box);
    expect(fake.pixels, everyElement([1.0, 1.0, 1.0]));
  });

  test('a box that does not overlap the frame gives null', () {
    final detector = SpoofDetector.withInterpreter(FakeInterpreter());
    for (final bad in const [
      Rect.fromLTWH(double.nan, 0, 10, 10),
      Rect.fromLTWH(-30, 40, 20, 20),
      Rect.fromLTWH(100, 40, 20, 20),
      Rect.zero,
    ]) {
      expect(detector.liveProbability(frame, bad), isNull, reason: '$bad');
    }
  });

  test('an out-of-range live class is never replaced by another class', () {
    for (final index in [-1, 3]) {
      final detector = SpoofDetector.withInterpreter(
        FakeInterpreter([9, 9, 9]),
        liveIndex: index,
      );
      expect(detector.liveProbability(frame, box), isNull);
    }
  });

  test('dispose is idempotent and later use throws StateError', () {
    final fake = FakeInterpreter();
    final detector = SpoofDetector.withInterpreter(fake)
      ..dispose()
      ..dispose();
    expect(fake.closes, 1);
    expect(detector.isAvailable, isFalse);
    expect(() => detector.liveProbability(frame, box), throwsStateError);
  });

  group('load', () {
    late List<FakeInterpreter> made;
    setUp(() => made = []);

    SpoofDetector detector({
      List<double> scores = const [0, 5, 0],
      int liveIndex = 1,
      Future<void>? gate,
    }) =>
        SpoofDetector(modelAsset: 'spoof.tflite', liveIndex: liveIndex)
          ..interpreterLoader = (asset) async {
            expect(asset, 'spoof.tflite');
            await gate;
            made.add(FakeInterpreter(scores));
            return made.last;
          };

    test('twice, in turn or at once, keeps a single interpreter', () async {
      final d = detector();
      await Future.wait([d.load(), d.load()]);
      await d.load();
      expect(d.isAvailable, isTrue);
      d.dispose();
      expect(made.map((i) => i.closes), [1]);
    });

    test('finishing after dispose closes the interpreter', () async {
      final gate = Completer<void>();
      final d = detector(gate: gate.future);
      final loading = d.load();
      d.dispose();
      gate.complete();
      await loading;
      expect(d.isAvailable, isFalse);
      expect(made.single.closes, 1);
    });

    test('after dispose reports an error', () async {
      final d = detector()..dispose();
      await d.load();
      expect(d.isAvailable, isFalse);
      expect(d.loadError, contains('disposed'));
      expect(made, isEmpty);
    });

    test('an unsuitable model is reported and closed', () async {
      final d = detector(scores: [0, 1]);
      await d.load();
      expect(d.isAvailable, isFalse);
      expect(d.loadError, contains('3'));
      expect(made.single.closes, 1);
    });

    test('an out-of-range live class is reported', () async {
      final d = detector(liveIndex: 3);
      await d.load();
      expect(d.isAvailable, isFalse);
      expect(d.loadError, contains('liveIndex'));
    });

    test('can be retried after a failure', () async {
      final d = SpoofDetector(modelAsset: 'x');
      d.interpreterLoader = (_) async => throw StateError('no such asset');
      await d.load();
      expect(d.loadError, contains('no such asset'));
      d.interpreterLoader = (_) async => FakeInterpreter();
      await d.load();
      expect(d.isAvailable, isTrue);
      expect(d.loadError, isNull);
    });
  });
}
