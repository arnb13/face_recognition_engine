// Who is in front of the camera, and which way up they are.
import 'dart:async';

import 'package:camera/camera.dart' show CameraImage;
import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:face_recognition_engine/src/ui/camera_utils.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'screen_harness.dart';

const headTurn = RecognitionConfig(
  requireBlink: false,
  requireSmile: false,
  requireHeadTurn: true,
);

/// What `DeviceOrientationManager.getUiOrientation` of camera_android_camerax
/// (0.7.0 to 0.7.6+5) reports for a display [rotation] in degrees.
DeviceOrientation pluginOrientation(
  int rotation, {
  required bool landscapeWindow,
}) => switch ((landscapeWindow, rotation < 180)) {
  (false, true) => DeviceOrientation.portraitUp,
  (false, false) => DeviceOrientation.portraitDown,
  (true, true) => DeviceOrientation.landscapeLeft,
  (true, false) => DeviceOrientation.landscapeRight,
};

int? rotationFor(
  DeviceOrientation reported, {
  required Size display,
  required int sensor,
  CameraLensDirection lens = CameraLensDirection.front,
}) => inputImageFromCameraImage(
  CameraImage.fromPlatformInterface(nv21Frame()),
  CameraDescription(name: 'c', lensDirection: lens, sensorOrientation: sensor),
  reported,
  display,
)?.rotationDegrees;

void main() {
  late Harness h;
  Object? result;

  setUp(() {
    h = Harness()..install();
    result = null;
  });

  Future<void> open(WidgetTester tester, Widget screen) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => GestureDetector(
            onTap: () async => result = await Navigator.of(
              context,
            ).push<Object?>(MaterialPageRoute(builder: (_) => screen)),
            child: const Text('home'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('home'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await Harness.settle(tester);
  }

  Future<void> later(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 1));
    await Harness.settle(tester);
  }

  group('Android frame rotation', () {
    const portrait = Size(1600, 2560), landscape = Size(2560, 1600);

    for (final (natural, sensors) in [
      (portrait, [90, 270]),
      (landscape, [0, 180]),
    ]) {
      final name = natural == portrait ? 'portrait' : 'landscape';
      test('is right on a naturally $name device', () {
        for (final lens in [
          CameraLensDirection.front,
          CameraLensDirection.back,
        ]) {
          for (final sensor in sensors) {
            for (final rotation in [0, 90, 180, 270]) {
              final display = rotation % 180 == 0 ? natural : natural.flipped;
              // The window's shape differs from the display's in split screen.
              for (final window in [true, false]) {
                // The formula in the plugin's own rotated_preview_utils.dart.
                final expected = lens == CameraLensDirection.front
                    ? (sensor + rotation) % 360
                    : (sensor - rotation) % 360;
                expect(
                  rotationFor(
                    pluginOrientation(rotation, landscapeWindow: window),
                    display: display,
                    sensor: sensor,
                    lens: lens,
                  ),
                  expected,
                  reason:
                      '$lens, sensor $sensor, rotation $rotation, '
                      'landscape window: $window',
                );
              }
            }
          }
        }
      });
    }

    test('is right on a tablet whose motion sensor never reports', () {
      // CameraController starts out with portraitUp.
      expect(
        rotationFor(
          DeviceOrientation.portraitUp,
          display: landscape,
          sensor: 0,
        ),
        0,
      );
    });

    test('goes by the report when the display is unknown', () {
      for (final (reported, expected) in [
        (DeviceOrientation.landscapeLeft, 0),
        (DeviceOrientation.portraitUp, 90),
        (DeviceOrientation.landscapeRight, 180),
        (DeviceOrientation.portraitDown, 270),
      ]) {
        expect(rotationFor(reported, display: Size.zero, sensor: 0), expected);
      }
    });

    test('external cameras tell nothing about the device', () {
      expect(
        rotationFor(
          DeviceOrientation.portraitUp,
          display: portrait,
          sensor: 0,
          lens: CameraLensDirection.external,
        ),
        0,
      );
    });

    testWidgets('uses the display the screen is on', (tester) async {
      tester.platformDispatcher.displays.first.size = landscape;
      addTearDown(tester.platformDispatcher.displays.first.reset);
      h.camera.cameras = const [
        CameraDescription(
          name: 'front',
          lensDirection: CameraLensDirection.front,
          sensorOrientation: 0,
        ),
      ];
      await open(tester, const EnrollmentScreen(modelAsset: 'model'));
      await h.frame(tester, [face()]);
      expect((h.lastImage!['metadata'] as Map)['rotation'], 0);
      tester.platformDispatcher.displays.first.size = portrait;
      await h.frame(tester, [face()]);
      expect((h.lastImage!['metadata'] as Map)['rotation'], 90);
    });
  });

  group('enrollment', () {
    const screen = EnrollmentScreen(modelAsset: 'model');

    Future<void> hold(
      WidgetTester tester, {
      double yaw = 0,
      int id = 1,
      int frames = 5,
    }) async {
      for (var i = 0; i < frames; i++) {
        await h.frame(tester, [face(yaw: yaw, id: id)]);
      }
      await tester.pump(const Duration(milliseconds: 400));
      await Harness.settle(tester);
    }

    List<List<double>> templates() => (result! as EnrollmentResult).templates;

    testWidgets('starts over for someone who took over', (tester) async {
      await open(tester, screen);
      await hold(tester);
      await hold(tester, yaw: -20);
      expect(find.textContaining('2/3'), findsOneWidget);
      h.interpreter.output = unitVector(1);
      await hold(tester, id: 2, frames: 4);
      expect(find.textContaining('2/3'), findsOneWidget);
      await hold(tester, id: 2, frames: 1);
      expect(find.text('0/3  •  Look straight ahead'), findsOneWidget);
      await hold(tester, id: 2);
      await hold(tester, id: 2, yaw: -20);
      await hold(tester, id: 2, yaw: 20);
      await later(tester);
      expect(templates(), List.filled(3, unitVector(1)));
    });

    testWidgets('notices them after a gap even if the id is the same', (
      tester,
    ) async {
      await open(tester, screen);
      await hold(tester);
      await h.frame(tester, []);
      h.interpreter.output = unitVector(1);
      await hold(tester);
      expect(find.text('0/3  •  Look straight ahead'), findsOneWidget);
    });

    testWidgets('notices them after a dialog even if the id is the same', (
      tester,
    ) async {
      await open(tester, screen);
      await hold(tester);
      await hold(tester, frames: 2); // Still the first person.
      final context = tester.element(find.byType(Scaffold));
      unawaited(
        showDialog<void>(context: context, builder: (_) => const Text('host')),
      );
      await later(tester);
      h.interpreter.output = unitVector(1);
      await hold(tester);
      Navigator.of(context, rootNavigator: true).pop();
      await later(tester);
      await hold(tester);
      expect(find.text('0/3  •  Look straight ahead'), findsOneWidget);
    });

    testWidgets('never holds up one person whose id changes every frame', (
      tester,
    ) async {
      await open(tester, screen);
      await hold(tester);
      var id = 1;
      // Turned views may look like anybody: no published figure says otherwise.
      for (final (axis, yaw) in [(1, -20.0), (2, 20.0)]) {
        h.interpreter.output = unitVector(0);
        for (final passing in [0.0, 5.0, 12.0]) {
          await h.frame(tester, [face(yaw: passing * yaw.sign, id: ++id)]);
          await h.frame(tester, []);
        }
        h.interpreter.output = unitVector(axis);
        await hold(tester, yaw: yaw, id: ++id);
      }
      await later(tester);
      expect(templates(), [unitVector(0), unitVector(1), unitVector(2)]);
    });

    testWidgets('poor front views in passing do not add up', (tester) async {
      await open(tester, screen);
      await hold(tester);
      h.interpreter.output = unitVector(1);
      for (var i = 0; i < 4; i++) {
        await hold(tester, id: 2, frames: 3);
        await h.frame(tester, [face(id: 2, yaw: 10)]);
      }
      expect(find.textContaining('1/3'), findsOneWidget);
    });

    testWidgets('one good front view settles it', (tester) async {
      await open(tester, screen);
      await hold(tester);
      h.interpreter.output = unitVector(1);
      await hold(tester, id: 2, frames: 4);
      h.interpreter.output = [
        0.5,
        0.8660254037844386,
        ...List.filled(190, 0.0),
      ];
      await hold(tester, id: 2, frames: 1);
      final runs = h.interpreter.runs;
      h.interpreter.output = unitVector(1);
      await hold(tester, id: 2, frames: 6);
      expect(h.interpreter.runs, runs);
      expect(find.textContaining('1/3'), findsOneWidget);
    });
  });

  group('a head turn under changing ids', () {
    Widget screen() => DetectionScreen(
      candidates: [
        for (final i in [0, 1])
          FaceProfile(
            id: '$i',
            name: '$i',
            photoPath: '',
            templates: [unitVector(i)],
          ),
      ],
      config: headTurn,
      modelAsset: 'model',
    );

    testWidgets('passes for one head turning', (tester) async {
      await open(tester, screen());
      for (final (i, yaw) in [0.0, 8.0, 16.0, 24.0].indexed) {
        await h.frame(tester, [face(id: i, yaw: yaw)]);
      }
      await later(tester);
      expect((result! as DetectionResult).profile.id, '0');
    });

    for (final (name, frames) in <(String, List<Map<String, dynamic>?>)>[
      (
        'photos of a straight and a turned head',
        [face(), face(id: 2, yaw: 24)],
      ),
      (
        'a face elsewhere',
        [
          face(),
          face(yaw: 16),
          face(id: 2, yaw: 24, box: const Rect.fromLTWH(30, 40, 18, 28)),
        ],
      ),
      (
        'a face after a gap',
        [face(), face(yaw: 16), null, face(id: 2, yaw: 24)],
      ),
    ]) {
      testWidgets('does not pass for $name', (tester) async {
        await open(tester, screen());
        for (final f in frames) {
          await h.frame(tester, [?f]);
        }
        await later(tester);
        expect(result, isNull);
        expect(find.text('Look straight ahead'), findsOneWidget);
      });
    }

    testWidgets('does not pass for the photo of someone else', (tester) async {
      await open(tester, screen());
      await h.frame(tester, [face()]);
      h.interpreter.outputs = [unitVector(0), unitVector(1)];
      await h.frame(tester, [face(yaw: 16)]);
      await h.frame(tester, [face(id: 2, yaw: 24)]);
      await later(tester);
      expect(h.interpreter.outputs, isEmpty);
      expect(result, isNull);
      expect(find.text('Look straight ahead'), findsOneWidget);
    });

    testWidgets('a passed check still ends with the id', (tester) async {
      const small = Rect.fromLTWH(8, 12, 6, 8);
      await open(tester, screen());
      for (final yaw in [0.0, 24.0]) {
        await h.frame(tester, [face(box: small, yaw: yaw)]);
      }
      expect(find.text('Move a bit closer'), findsOneWidget);
      await h.frame(tester, [face(id: 2, box: small, yaw: 24)]);
      expect(find.text('Look straight ahead'), findsOneWidget);
      expect(h.interpreter.runs, 0);
    });
  });
}
