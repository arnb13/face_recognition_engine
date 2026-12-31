// ignore_for_file: deprecated_member_use
import 'dart:async';

import 'package:camera/camera.dart' show CameraImage;
import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:face_recognition_engine/src/ui/camera_utils.dart';
import 'package:face_recognition_engine/src/ui/face_camera_session.dart';
import 'package:flutter/cupertino.dart' as cupertino;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' as legacy;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'screen_harness.dart';

const noLiveness = RecognitionConfig(livenessEnabled: false);
const blink = RecognitionConfig(requireSmile: false);
const smile = RecognitionConfig(requireBlink: false);
const oneShot = EnrollmentScreen(
  modelAsset: 'model',
  config: RecognitionConfig(enrollSamples: 1),
);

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

Widget detection(RecognitionConfig config) => DetectionScreen(
  candidates: [
    FaceProfile(
      id: 'ann',
      name: 'ann',
      photoPath: '',
      templates: [unitVector(0)],
    ),
  ],
  config: config,
  modelAsset: 'model',
);

/// Any locale, English strings: what a translated app looks like to us.
class AnyLocale<T> extends LocalizationsDelegate<T> {
  const AnyLocale(this.make);
  final T Function() make;
  @override
  bool isSupported(Locale locale) => true;
  @override
  Future<T> load(Locale locale) => SynchronousFuture<T>(make());
  @override
  bool shouldReload(AnyLocale<T> old) => false;
}

class RtlWidgets extends DefaultWidgetsLocalizations {
  @override
  TextDirection get textDirection => TextDirection.rtl;
}

class ErrorCamera extends FakeCamera {
  final errors = StreamController<CameraErrorEvent>.broadcast();
  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) => errors.stream;

  final orientations =
      StreamController<DeviceOrientationChangedEvent>.broadcast();
  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      orientations.stream;
}

/// Closes the screens inside the test, so nothing leaks into the next one.
void check(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name, (t) async {
      try {
        await body(t);
      } finally {
        await t.pumpWidget(const SizedBox());
        await Harness.settle(t);
      }
    });

void main() {
  late Harness h;
  Object? result;
  late bool returned;
  setUp(() {
    h = Harness()..install();
    result = null;
    returned = false;
  });

  Future<void> open(
    WidgetTester tester,
    Widget screen, {
    Widget Function(Widget home)? host,
  }) async {
    final home = Builder(
      builder: (context) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () async {
          result = await Navigator.of(
            context,
          ).push<Object?>(MaterialPageRoute(builder: (_) => screen));
          returned = true;
        },
        child: const Center(
          child: Text('home', textDirection: TextDirection.ltr),
        ),
      ),
    );
    await tester.pumpWidget(host?.call(home) ?? MaterialApp(home: home));
    await tester.tap(find.text('home'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await Harness.settle(tester);
  }

  Future<void> leave(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 1));
    await Harness.settle(tester);
  }

  void lifecycle(WidgetTester tester, List<AppLifecycleState> states) =>
      states.forEach(tester.binding.handleAppLifecycleStateChanged);

  void hostDialog(WidgetTester tester) => unawaited(
    showDialog<void>(
      context: tester.element(find.byType(Scaffold).first),
      builder: (_) => const Text('host'),
    ),
  );
  NavigatorState nav(WidgetTester tester) =>
      tester.state<NavigatorState>(find.byType(Navigator).first);

  check('resume waits for the old camera to be released', (t) async {
    await open(t, detection(blink));
    h.camera.disposing = Completer();
    lifecycle(t, [...toBackground, ...toForeground]);
    await Harness.settle(t);
    h.camera.disposing!.complete();
    await Harness.settle(t);
    expect(h.camera.log, ['create 1', 'dispose 1', 'create 2']);
  });

  check('next screen after Back waits for the old camera', (t) async {
    createRecognizer = (_) async =>
        FaceRecognizer.withInterpreter(FakeInterpreter());
    await open(t, detection(blink));
    nav(t).pop();
    unawaited(
      nav(t).push(MaterialPageRoute<void>(builder: (_) => detection(blink))),
    );
    await Harness.settle(t);
    await leave(t);
    await leave(t);
    expect(h.camera.log, ['create 1', 'dispose 1', 'create 2']);
  });

  check('enrollment finishing under a host dialog returns', (t) async {
    await open(t, oneShot);
    for (var i = 0; i < 5; i++) {
      await h.frame(t, [face()]);
    }
    hostDialog(t);
    await t.pump(const Duration(milliseconds: 400));
    await leave(t);
    nav(t).maybePop();
    await leave(t);
    await leave(t);
    expect(h.camera.open, isEmpty);
    expect(returned, isTrue, reason: 'stuck without camera');
    expect(result, isA<EnrollmentResult>());
  });

  check('match under a host dialog returns', (t) async {
    await open(t, detection(noLiveness));
    h.camera.disposing = Completer();
    await h.frame(t, [face()]);
    hostDialog(t);
    await t.pump();
    h.camera.disposing!.complete();
    await leave(t);
    nav(t).maybePop();
    await leave(t);
    await leave(t);
    expect(returned, isTrue, reason: 'stuck without camera');
    expect(result, isA<DetectionResult>());
  });

  Widget arabicLegacyHost(Widget home) => legacy.MaterialApp(
    locale: const Locale('ar'),
    supportedLocales: const [Locale('ar')],
    localizationsDelegates: [
      AnyLocale<legacy.MaterialLocalizations>(
        () => const legacy.DefaultMaterialLocalizations(),
      ),
      AnyLocale<cupertino.CupertinoLocalizations>(
        () => const cupertino.DefaultCupertinoLocalizations(),
      ),
      AnyLocale<WidgetsLocalizations>(RtlWidgets.new),
    ],
    home: home,
  );

  check('old-Material host in a non-English locale', (t) async {
    await open(t, oneShot, host: arabicLegacyHost);
    expect(t.takeException(), isNull);
    expect(find.text('Enroll Face'), findsOneWidget);
  });

  check('the "turn right" arrow points right in RTL', (t) async {
    await open(
      t,
      const Directionality(
        textDirection: TextDirection.rtl,
        child: EnrollmentScreen(modelAsset: 'model'),
      ),
    );
    for (var i = 0; i < 5; i++) {
      await h.frame(t, [face()]);
    }
    await t.pump(const Duration(milliseconds: 400));
    await Harness.settle(t);
    expect(find.textContaining('Turn your head right'), findsOneWidget);
    final icon = find.byIcon(Icons.arrow_forward);
    final flips = find.descendant(of: icon, matching: find.byType(Transform));
    expect(flips, findsNothing, reason: 'icon is mirrored: points left');
  });

  for (final (size, scale) in [
    (const Size(568, 320), 1.0),
    (const Size(568, 320), 2.0),
    (const Size(320, 568), 2.0),
    (const Size(320, 568), 3.0),
  ]) {
    check('failure dialog fits $size at $scale', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      t.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearAllTestValues);
      await open(t, detection(blink.copyWith(livenessTimeoutSec: 0)));
      await h.frame(t, [face()]);
      await t.pump(const Duration(seconds: 1));
      expect(t.takeException(), isNull);
      await t.tap(find.text('Retry'));
      await leave(t);
      await leave(t);
      expect(find.text('Liveness Failed'), findsNothing);
    });
    check('enrollment status fits $size at $scale', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      t.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearAllTestValues);
      await open(t, const EnrollmentScreen(modelAsset: 'model'));
      await h.frame(t, []);
      expect(t.takeException(), isNull);
      final text = find.textContaining('Position your face');
      expect(t.getRect(text).top, greaterThan(56));
    });
  }

  check('Retry after the camera failed behind the dialog', (t) async {
    await open(t, detection(blink.copyWith(livenessTimeoutSec: 0)));
    await h.frame(t, [face()]);
    await t.pump(const Duration(seconds: 1));
    lifecycle(t, toBackground);
    await Harness.settle(t);
    h.camera.openError = CameraException('CameraAccessDenied', 'no');
    lifecycle(t, toForeground);
    await Harness.settle(t);
    await t.tap(find.text('Retry'));
    await leave(t);
    expect(find.textContaining('permission denied'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  check('detector closes when removed with the dialog up', (t) async {
    await open(t, detection(blink.copyWith(livenessTimeoutSec: 0)));
    await h.frame(t, [face()]);
    await t.pump(const Duration(seconds: 1));
    await t.pumpWidget(const SizedBox());
    await Harness.settle(t);
    expect(h.detectorCloses, 1);
  });

  check('a finished screen does not reopen the camera', (t) async {
    await open(t, detection(noLiveness));
    await h.frame(t, [face()]);
    lifecycle(t, [...toBackground, ...toForeground]);
    await Harness.settle(t);
    expect(h.camera.log, ['create 1', 'dispose 1']);
    await leave(t);
  });

  check('liveness does not carry from an untracked face', (t) async {
    await open(t, detection(blink.copyWith(minFaceWidthFraction: 0.5)));
    const small = Rect.fromLTWH(8, 12, 10, 12);
    for (final eyes in [0.9, 0.1, 0.9]) {
      await h.frame(t, [face(box: small, id: null, eyes: eyes)]);
    }
    await h.frame(t, [face(id: 2)]);
    expect(h.interpreter.runs, 0);
    await leave(t);
  });

  check('noise around the threshold is not a smile', (t) async {
    await open(t, detection(smile));
    await h.frame(t, [face(smile: 0.699)]);
    await h.frame(t, [face(smile: 0.701)]);
    expect(h.interpreter.runs, 0);
    await leave(t);
  });

  check('noise around the threshold is no head turn', (t) async {
    await open(
      t,
      detection(
        const RecognitionConfig(
          requireBlink: false,
          requireSmile: false,
          requireHeadTurn: true,
        ),
      ),
    );
    await h.frame(t, [face(yaw: 19.9)]);
    await h.frame(t, [face(yaw: 20.1)]);
    expect(h.interpreter.runs, 0);
    await leave(t);
  });

  check('prompts are announced', (t) async {
    final handle = t.ensureSemantics();
    await open(t, detection(blink));
    expect(
      t.getSemantics(find.text('Blink your eyes')),
      isSemantics(isLiveRegion: true),
    );
    handle.dispose();
  });

  check('a camera that fails while running says so', (t) async {
    final camera = ErrorCamera();
    h.camera = camera;
    h.install();
    await open(t, detection(blink));
    camera.errors.add(const CameraErrorEvent(1, 'camera in use'));
    await Harness.settle(t);
    expect(find.textContaining('camera in use'), findsOneWidget);
    // The camera recovered; an unrelated change must not bring the error back.
    await h.frame(t, [face()]);
    camera.orientations.add(
      const DeviceOrientationChangedEvent(DeviceOrientation.landscapeLeft),
    );
    await Harness.settle(t);
    expect(find.textContaining('camera in use'), findsNothing);
  });

  check('the clock stops under a host dialog', (t) async {
    await open(t, detection(blink.copyWith(livenessTimeoutSec: 1)));
    await h.frame(t, [face()]);
    hostDialog(t);
    await leave(t);
    await h.frame(t, [face()]);
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1100)),
    );
    nav(t).pop();
    await leave(t);
    await h.frame(t, [face()]);
    await leave(t);
    expect(find.text('Liveness Failed'), findsNothing);
  });

  check('no face detection while nobody can use the result', (t) async {
    await open(t, detection(blink.copyWith(livenessTimeoutSec: 0)));
    await h.frame(t, [face()]);
    await t.pump(const Duration(seconds: 1));
    final before = h.detections;
    await h.frame(t, [face()]);
    expect(h.detections, before, reason: 'behind the failure dialog');
    await t.tap(find.text('Retry'));
    await leave(t);
    hostDialog(t);
    await leave(t);
    await h.frame(t, [face()]);
    expect(h.detections, before, reason: 'under a dialog of the host');
  });

  group('stays right', () {
    check('rapid background and foreground, 5 times', (t) async {
      await open(t, detection(blink));
      for (var i = 0; i < 5; i++) {
        lifecycle(t, [...toBackground, ...toForeground]);
        if (i.isOdd) await t.pump();
      }
      await Harness.settle(t);
      expect(h.camera.open, hasLength(1));
      expect(h.camera.streaming, isTrue);
      await h.frame(t, [face()]);
      expect(h.detections, 1);
    });

    check('background while the model loads, then while listing', (t) async {
      h.loading = Completer();
      await open(t, detection(blink));
      lifecycle(t, toBackground);
      h.loading!.complete();
      await Harness.settle(t);
      expect(h.camera.log, isEmpty);
      h.camera.listing = Completer();
      lifecycle(t, [...toForeground, ...toBackground, ...toForeground]);
      h.camera.listing!.complete();
      await Harness.settle(t);
      expect(h.camera.log, ['create 1']);
      expect(find.text('Blink your eyes'), findsOneWidget);
    });

    check('background during detection drops the frame', (t) async {
      await open(t, detection(noLiveness));
      h.detecting = Completer();
      await h.frame(t, [face()]);
      lifecycle(t, [...toBackground, ...toForeground]);
      await Harness.settle(t);
      h.detecting!.complete();
      h.detecting = null;
      await Harness.settle(t);
      expect(h.interpreter.runs, 0);
      await h.frame(t, [face()]);
      expect(h.interpreter.runs, 1);
      await leave(t);
    });

    check('background in the capture flash continues enrollment', (t) async {
      await open(t, const EnrollmentScreen(modelAsset: 'model'));
      for (var i = 0; i < 5; i++) {
        await h.frame(t, [face()]);
      }
      lifecycle(t, [...toBackground, ...toForeground]);
      await t.pump(const Duration(milliseconds: 400));
      await Harness.settle(t);
      for (final yaw in [-20.0, 20.0]) {
        for (var i = 0; i < 5; i++) {
          await h.frame(t, [face(yaw: yaw)]);
        }
        await t.pump(const Duration(milliseconds: 400));
        await Harness.settle(t);
      }
      await leave(t);
      expect((result! as EnrollmentResult).templates, hasLength(3));
    });

    for (var bits = 0; bits < 8; bits++) {
      for (final random in [false, true]) {
        check('challenges $bits random $random can be passed', (t) async {
          await open(
            t,
            detection(
              RecognitionConfig(
                requireBlink: bits & 1 != 0,
                requireHeadTurn: bits & 2 != 0,
                requireSmile: bits & 4 != 0,
                randomizeLiveness: random,
              ),
            ),
          );
          await h.frame(t, [face(yaw: 30, smile: 1)]);
          expect(h.interpreter.runs, bits == 0 ? 1 : 0);
          for (final f in [
            face(),
            face(eyes: 0.1),
            face(),
            face(yaw: 30),
            face(),
            face(),
            face(smile: 1),
          ]) {
            if (h.interpreter.runs == 0) await h.frame(t, [f]);
          }
          await leave(t);
          expect(returned, isTrue);
        });
      }
    }

    test('Android rotation follows the plugin formula', () {
      const display = {
        DeviceOrientation.portraitUp: 0,
        DeviceOrientation.landscapeLeft: 90,
        DeviceOrientation.portraitDown: 180,
        DeviceOrientation.landscapeRight: 270,
      };
      for (final front in [true, false]) {
        for (final sensor in [90, 270]) {
          for (final MapEntry(key: o, value: d) in display.entries) {
            final input = inputImageFromCameraImage(
              CameraImage.fromPlatformInterface(nv21Frame()),
              CameraDescription(
                name: 'c',
                lensDirection: front
                    ? CameraLensDirection.front
                    : CameraLensDirection.back,
                sensorOrientation: sensor,
              ),
              o,
              Size.zero,
            )!;
            expect(
              input.rotationDegrees,
              (front ? sensor + d : sensor - d) % 360,
            );
            expect(input.pixelsMirrored, isFalse);
          }
        }
      }
    });
  });
}
