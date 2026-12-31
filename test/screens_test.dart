// The old-Material host is the point of one of these tests.
// ignore_for_file: deprecated_member_use
import 'dart:async';

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:face_recognition_engine/src/ui/face_camera_session.dart';
import 'package:face_recognition_engine/src/ui/face_overlay_painter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' as legacy;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'screen_harness.dart';

const noLiveness = RecognitionConfig(livenessEnabled: false);
const blink = RecognitionConfig(requireSmile: false);
const smile = RecognitionConfig(requireBlink: false);

FaceProfile person(String id, int axis) =>
    FaceProfile(id: id, name: id, photoPath: '', templates: [unitVector(axis)]);

void main() {
  late Harness h;
  Object? result;
  late bool returned;

  setUp(() {
    h = Harness()..install();
    result = null;
    returned = false;
  });

  /// Shows a home page and opens [screen] from it, as an app would.
  Future<void> open(
    WidgetTester tester,
    Widget screen, {
    bool oldMaterial = false,
  }) async {
    final home = Builder(
      builder: (context) => GestureDetector(
        onTap: () async {
          result = await Navigator.of(
            context,
          ).push<Object?>(MaterialPageRoute(builder: (_) => screen));
          returned = true;
        },
        child: const Text('home'),
      ),
    );
    await tester.pumpWidget(
      oldMaterial ? legacy.MaterialApp(home: home) : MaterialApp(home: home),
    );
    await tester.tap(find.text('home'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await Harness.settle(tester);
  }

  Widget detection(RecognitionConfig config, {String? spoofModelAsset}) =>
      DetectionScreen(
        candidates: [person('ann', 0), person('bob', 1)],
        config: config,
        modelAsset: 'model',
        spoofModelAsset: spoofModelAsset,
      );

  Future<void> leave(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 1));
    await Harness.settle(tester);
  }

  void lifecycle(WidgetTester tester, List<AppLifecycleState> states) {
    states.forEach(tester.binding.handleAppLifecycleStateChanged);
  }

  const toBackground = [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ];
  const toForeground = [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ];

  group('camera', () {
    testWidgets('matches a face and hands back the person', (tester) async {
      await open(tester, detection(noLiveness));
      await h.frame(tester, [face()]);
      await leave(tester);
      expect((result! as DetectionResult).profile.id, 'ann');
      expect(h.camera.open, isEmpty);
      expect(h.interpreter.closed, isTrue);
      expect(h.detectorCloses, 1);
    });

    testWidgets('is released before the result is returned', (tester) async {
      await open(tester, detection(noLiveness));
      h.camera.disposing = Completer();
      await h.frame(tester, [face()]);
      await leave(tester);
      expect(returned, isFalse);
      h.camera.disposing!.complete();
      await leave(tester);
      expect(returned, isTrue);
    });

    testWidgets('leaving while it detects never touches the closed model', (
      tester,
    ) async {
      await open(tester, detection(noLiveness));
      h.detecting = Completer();
      await h.frame(tester, [face()]);
      await tester.pumpWidget(const SizedBox());
      expect(h.detectorCloses, 0, reason: 'closed under a running detection');
      h.detecting!.complete();
      await Harness.settle(tester);
      expect(h.interpreter.closed, isTrue);
      expect(h.interpreter.runs, 0);
      expect(h.detectorCloses, 1);
    });

    testWidgets('leaving while the cameras are listed opens none', (
      tester,
    ) async {
      h.camera.listing = Completer();
      await open(tester, detection(noLiveness));
      await tester.pumpWidget(const SizedBox());
      h.camera.listing!.complete();
      await Harness.settle(tester);
      expect(h.camera.log, isEmpty);
      expect(h.interpreter.closed, isTrue);
    });

    for (final (name, screen) in [
      ('detection', detection(noLiveness)),
      ('enrollment', const EnrollmentScreen(modelAsset: 'model')),
    ]) {
      testWidgets('leaving $name while the model loads frees it', (
        tester,
      ) async {
        h.loading = Completer();
        await open(tester, screen);
        await tester.pumpWidget(const SizedBox());
        h.loading!.complete();
        await Harness.settle(tester);
        expect(h.interpreter.closed, isTrue);
        expect(h.camera.log, isEmpty);
      });
    }

    testWidgets('frames that overlap are dropped', (tester) async {
      await open(tester, detection(blink));
      h.detecting = Completer();
      await h.frame(tester, []);
      await h.frame(tester, []);
      expect(h.detections, 1);
      h.detecting!.complete();
      h.detecting = null;
      await Harness.settle(tester);
      await h.frame(tester, []);
      expect(h.detections, 2);
    });

    testWidgets('is released in the background and reopened after', (
      tester,
    ) async {
      await open(tester, detection(blink));
      expect(h.camera.open, {1});
      lifecycle(tester, toBackground);
      await Harness.settle(tester);
      expect(h.camera.open, isEmpty);
      lifecycle(tester, toForeground);
      await Harness.settle(tester);
      expect(h.camera.open, {2});
      expect(h.camera.streaming, isTrue);
    });

    testWidgets('a permission prompt does not restart it', (tester) async {
      await open(tester, detection(blink));
      lifecycle(tester, [
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);
      await Harness.settle(tester);
      expect(h.camera.log, ['create 1']);
    });

    testWidgets('permission denied is explained, then retried on return', (
      tester,
    ) async {
      h.camera.openError = CameraException('CameraAccessDenied', 'no');
      await open(tester, detection(noLiveness));
      expect(find.textContaining('permission denied'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      h.camera.openError = null;
      lifecycle(tester, [...toBackground, ...toForeground]);
      await Harness.settle(tester);
      expect(find.text('Scanning...'), findsOneWidget);
    });

    testWidgets('a device without cameras says so', (tester) async {
      h.camera.cameras = [];
      await open(tester, detection(noLiveness));
      expect(find.text('No camera found.'), findsOneWidget);
    });

    testWidgets('a failing detector is shown and recovers', (tester) async {
      await open(tester, detection(noLiveness));
      h.detectError = PlatformException(code: 'boom');
      await h.frame(tester, []);
      expect(find.textContaining('Could not analyse'), findsOneWidget);
      h.detectError = null;
      await h.frame(tester, []);
      expect(find.text('Scanning...'), findsOneWidget);
    });

    testWidgets('a match after Back leaves the caller alone', (tester) async {
      await open(tester, detection(noLiveness));
      h.detecting = Completer();
      await h.frame(tester, [face()]);
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      navigator.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Live Recognition'), findsOneWidget);
      h.detecting!.complete();
      await Harness.settle(tester);
      await leave(tester);
      expect(navigator.canPop(), isFalse);
      expect(find.text('home'), findsOneWidget);
    });
  });

  group('frames', () {
    testWidgets('Android: rotated upright, size gate on the upright width', (
      tester,
    ) async {
      await open(
        tester,
        detection(
          const RecognitionConfig(
            livenessEnabled: false,
            minFaceWidthFraction: 0.18,
          ),
        ),
      );
      // 10 of 48 px is 21% of the upright width, but 14% of the sensor's.
      await h.frame(tester, [face(box: const Rect.fromLTWH(8, 12, 10, 12))]);
      expect((h.lastImage!['metadata'] as Map)['rotation'], 270);
      await leave(tester);
      expect(returned, isTrue);
    });

    testWidgets('iOS: frames are already upright and not rotated again', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await open(tester, detection(noLiveness));
      const box = Rect.fromLTWH(8, 40, 20, 24);
      await h.frame(
        tester,
        [face(box: box)],
        image: bgraFrame(
          (x, y) => box.contains(Offset(x + .5, y + .5)) ? 255 : 0,
        ),
      );
      debugDefaultTargetPlatformOverride = null;
      expect(h.interpreter.runs, 1);
      expect(_reds(h.interpreter.lastInput!), everyElement(closeTo(1, 1e-6)));
      await leave(tester);
    });

    testWidgets('the largest face is the one matched', (tester) async {
      await open(tester, detection(noLiveness));
      await h.frame(tester, [
        face(box: const Rect.fromLTWH(0, 0, 4, 4), id: 2),
        face(),
      ]);
      await leave(tester);
      expect(returned, isTrue);
    });

    test('the overlay follows the preview', () {
      FaceBoxPainter painter({required bool mirror}) => FaceBoxPainter(
        rect: const Rect.fromLTWH(10, 20, 30, 40),
        imageSize: const Size(100, 200),
        mirror: mirror,
        color: const Color(0xFF000000),
      );
      const canvas = Size(200, 400);
      expect(
        painter(mirror: false).boxOn(canvas),
        const Rect.fromLTWH(20, 40, 60, 80),
      );
      expect(
        painter(mirror: true).boxOn(canvas),
        const Rect.fromLTWH(120, 40, 60, 80),
      );
    });
  });

  group('liveness', () {
    testWidgets('a blink passes and matches', (tester) async {
      await open(tester, detection(blink));
      await h.frame(tester, [face()]);
      await h.frame(tester, [face(eyes: 0.1)]);
      expect(h.interpreter.runs, 0);
      await h.frame(tester, [face()]);
      await leave(tester);
      expect((result! as DetectionResult).profile.id, 'ann');
    });

    testWidgets('a photo of a smile does not pass', (tester) async {
      await open(tester, detection(smile));
      for (var i = 0; i < 5; i++) {
        await h.frame(tester, [face(smile: 0.95)]);
      }
      expect(h.interpreter.runs, 0);
      expect(find.text('Relax your face, then smile'), findsOneWidget);
      for (var i = 0; i < 5; i++) {
        await h.frame(tester, [face(smile: 0.1)]);
      }
      await h.frame(tester, [face(smile: 0.95)]);
      await leave(tester);
      expect(returned, isTrue);
    });

    testWidgets('a photo of a turned head does not pass', (tester) async {
      await open(
        tester,
        detection(
          const RecognitionConfig(
            requireBlink: false,
            requireSmile: false,
            requireHeadTurn: true,
          ),
        ),
      );
      await h.frame(tester, [face(yaw: 30)]);
      await h.frame(tester, [face(yaw: 30)]);
      expect(h.interpreter.runs, 0);
      await h.frame(tester, [face()]);
      await h.frame(tester, [face(yaw: -30)]);
      await leave(tester);
      expect(returned, isTrue);
    });

    testWidgets('does not carry over to another face', (tester) async {
      await open(tester, detection(blink.copyWith(minFaceWidthFraction: 0.5)));
      const small = Rect.fromLTWH(8, 12, 10, 12);
      await h.frame(tester, [face(box: small)]);
      await h.frame(tester, [face(box: small, eyes: 0.1)]);
      await h.frame(tester, [face(box: small)]);
      expect(find.text('Move a bit closer'), findsOneWidget);
      await h.frame(tester, [face(id: 2)]);
      expect(h.interpreter.runs, 0);
      expect(find.text('Blink your eyes'), findsOneWidget);
    });

    testWidgets('open eyes on one face and closed on another is no blink', (
      tester,
    ) async {
      await open(tester, detection(blink));
      await h.frame(tester, [face()]);
      await h.frame(tester, [face(id: 2, eyes: 0.1)]);
      await h.frame(tester, [face()]);
      expect(h.interpreter.runs, 0);
    });

    testWidgets('is asked again after the app was in the background', (
      tester,
    ) async {
      await open(tester, detection(blink.copyWith(minFaceWidthFraction: 0.9)));
      for (final eyes in [0.9, 0.1, 0.9]) {
        await h.frame(tester, [face(eyes: eyes)]);
      }
      expect(find.text('Move a bit closer'), findsOneWidget);
      lifecycle(tester, [...toBackground, ...toForeground]);
      await Harness.settle(tester);
      expect(find.text('Blink your eyes'), findsOneWidget);
    });

    testWidgets('the clock waits for a face, then runs without one', (
      tester,
    ) async {
      Future<void> second() => tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1100)),
      );
      await open(tester, detection(blink.copyWith(livenessTimeoutSec: 1)));
      await second();
      await h.frame(tester, [face()]);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Liveness Failed'), findsNothing);
      await second();
      await h.frame(tester, []);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Liveness Failed'), findsOneWidget);
    });

    testWidgets('Back on the failure dialog closes the screen', (tester) async {
      await open(tester, detection(blink.copyWith(livenessTimeoutSec: 0)));
      await h.frame(tester, [face()]);
      await tester.pump(const Duration(seconds: 1));
      await tester.binding.handlePopRoute();
      await leave(tester);
      await leave(tester);
      expect(returned, isTrue);
      expect(result, isNull);
      expect(find.text('home'), findsOneWidget);
    });

    testWidgets('Retry starts over', (tester) async {
      await open(tester, detection(blink.copyWith(livenessTimeoutSec: 0)));
      await h.frame(tester, [face()]);
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('Retry'));
      await leave(tester);
      expect(find.text('Blink your eyes'), findsOneWidget);
      expect(h.camera.streaming, isTrue);
    });
  });

  group('anti-spoofing', () {
    testWidgets('a low score blocks the match', (tester) async {
      final model = FakeInterpreter()..output = [0.9, 0.1, 0];
      createSpoofDetector = (_) =>
          _LoadedSpoofDetector(model, applySoftmax: false);
      await open(
        tester,
        detection(
          noLiveness.copyWith(passiveSpoofEnabled: true),
          spoofModelAsset: 'spoof',
        ),
      );
      await h.frame(tester, [face()]);
      expect(find.textContaining('Spoof suspected'), findsOneWidget);
      expect(h.interpreter.runs, 0);
      await tester.pumpWidget(const SizedBox());
      expect(model.closed, isTrue);
    });

    testWidgets('enabled without a model shows the warning', (tester) async {
      await open(
        tester,
        detection(noLiveness.copyWith(passiveSpoofEnabled: true)),
      );
      expect(
        find.textContaining('Anti-spoof model not available'),
        findsOneWidget,
      );
    });
  });

  group('enrollment', () {
    const screen = EnrollmentScreen(modelAsset: 'model');

    Future<void> pose(WidgetTester tester, double yaw, {int frames = 5}) async {
      for (var i = 0; i < frames; i++) {
        await h.frame(tester, [face(yaw: yaw)]);
      }
      await tester.pump(const Duration(milliseconds: 400));
      await Harness.settle(tester);
    }

    testWidgets('captures front, right and left', (tester) async {
      await open(tester, screen);
      await pose(tester, 0);
      expect(find.textContaining('Turn your head right'), findsOneWidget);
      await pose(tester, -20);
      await pose(tester, 20);
      await leave(tester);
      final enrolled = result! as EnrollmentResult;
      expect(enrolled.templates, hasLength(3));
      expect(enrolled.photoJpg, isNotNull);
      expect(h.camera.open, isEmpty);
    });

    testWidgets('iOS: mirrored frames keep right on the right', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await open(tester, screen);
      Future<void> turn(double yaw) async {
        for (var i = 0; i < 5; i++) {
          await h.frame(tester, [
            face(yaw: yaw),
          ], image: bgraFrame((x, y) => 0));
        }
        await tester.pump(const Duration(milliseconds: 400));
        await Harness.settle(tester);
      }

      await turn(0);
      await turn(20);
      final moved = find.textContaining('Turn your head left').evaluate();
      debugDefaultTargetPlatformOverride = null;
      expect(moved, hasLength(1));
    });

    testWidgets('leaving during the capture flash pops nothing else', (
      tester,
    ) async {
      await open(
        tester,
        const EnrollmentScreen(
          modelAsset: 'model',
          config: RecognitionConfig(enrollSamples: 1),
        ),
      );
      for (var i = 0; i < 5; i++) {
        await h.frame(tester, [face()]);
      }
      await tester.pump(const Duration(milliseconds: 300));
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await leave(tester);
      expect(find.text('home'), findsOneWidget);
    });
  });

  group('an app still on package:flutter/material.dart', () {
    testWidgets('can open both screens and the failure dialog', (tester) async {
      await open(
        tester,
        const EnrollmentScreen(modelAsset: 'model'),
        oldMaterial: true,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('Enroll Face'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await leave(tester);

      await tester.pumpWidget(const SizedBox());
      h = Harness()..install();
      await open(
        tester,
        detection(blink.copyWith(livenessTimeoutSec: 0)),
        oldMaterial: true,
      );
      await h.frame(tester, [face()]);
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
      expect(find.text('Liveness Failed'), findsOneWidget);
    });
  });
}

/// The red channel of every pixel of a model input, whatever its nesting.
List<num> _reds(Object input) {
  final flat = <num>[];
  void walk(Object? value) =>
      value is List ? value.forEach(walk) : flat.add(value! as num);
  walk(input);
  return [for (var i = 0; i < flat.length; i += 3) flat[i]];
}

class _LoadedSpoofDetector extends SpoofDetector {
  _LoadedSpoofDetector(super.interpreter, {super.applySoftmax})
    : super.withInterpreter();

  @override
  Future<void> load() async {}
}
