// Behaviour that mutation testing showed the other tests did not pin down.
import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart' show CameraImage;
import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:face_recognition_engine/src/ui/face_camera_session.dart';
import 'package:face_recognition_engine/src/ui/face_overlay_painter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

import 'screen_harness.dart';

const noLiveness = RecognitionConfig(livenessEnabled: false);
const blink = RecognitionConfig(requireSmile: false);
const tiny = Rect.fromLTWH(8, 12, 4, 4);

/// A camera that behaves like Android's: there is one, whatever the id, so
/// disposing any id stops the frames. Orientation and opening are scriptable.
class SingleCamera extends FakeCamera {
  /// When set, the next camera to open waits for it.
  Completer<void>? opening;
  DeviceOrientation? orientation;
  bool _bound = false;
  MediaSettings? settings;
  ImageFormatGroup? format;

  @override
  Future<int> createCameraWithSettings(
    CameraDescription description,
    MediaSettings settings,
  ) async {
    final id = await super.createCameraWithSettings(description, settings);
    _bound = true;
    this.settings = settings;
    return id;
  }

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {
    format = imageFormatGroup;
    final wait = opening;
    opening = null;
    await wait?.future;
  }

  @override
  Future<void> dispose(int cameraId) async {
    await super.dispose(cameraId);
    _bound = false;
  }

  @override
  void send(CameraImageData frame) {
    if (_bound) super.send(frame);
  }

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      orientation == null
      ? const Stream.empty()
      : Stream.value(DeviceOrientationChangedEvent(orientation!));
}

class GapHarness extends Harness {
  final SingleCamera _camera = SingleCamera();

  @override
  SingleCamera get camera => _camera;
}

FaceProfile person(String id, int axis) =>
    FaceProfile(id: id, name: id, photoPath: '', templates: [unitVector(axis)]);

/// A 72x48 sensor frame whose brightness is [luma] of each sensor pixel.
CameraImageData grayFrame(
  int Function(int x, int y) luma, {
  int padding = 0,
  int raw = 17,
  int planes = 1,
}) {
  const width = 72, height = 48;
  final stride = width + padding;
  final bytes = Uint8List(stride * height * 3 ~/ 2)
    ..fillRange(stride * height, stride * height * 3 ~/ 2, 128);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      bytes[y * stride + x] = luma(x, y);
    }
  }
  return CameraImageData(
    format: CameraImageFormat(ImageFormatGroup.unknown, raw: raw),
    width: width,
    height: height,
    planes: [
      for (var i = 0; i < planes; i++)
        CameraImagePlane(bytes: bytes, bytesPerRow: stride),
    ],
  );
}

/// Announces a 72x48 frame but carries only a few bytes.
CameraImageData truncatedFrame() => CameraImageData(
  format: const CameraImageFormat(ImageFormatGroup.nv21, raw: 17),
  width: 72,
  height: 48,
  planes: [CameraImagePlane(bytes: Uint8List(100), bytesPerRow: 72)],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late GapHarness h;
  Object? result;
  late bool returned;

  setUp(() {
    h = GapHarness()..install();
    result = null;
    returned = false;
  });

  /// Opens a page with [push] from a home page, as an app would.
  Future<void> openWith(
    WidgetTester tester,
    Future<Object?> Function(BuildContext context) push,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => GestureDetector(
            onTap: () async {
              result = await push(context);
              returned = true;
            },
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

  Future<void> open(WidgetTester tester, Widget screen) => openWith(
    tester,
    (context) => Navigator.of(
      context,
    ).push<Object?>(MaterialPageRoute(builder: (_) => screen)),
  );

  Widget detection(
    RecognitionConfig config, {
    List<FaceProfile>? candidates,
    String? spoofModelAsset,
  }) => DetectionScreen(
    candidates: candidates ?? [person('ann', 0), person('bob', 1)],
    config: config,
    modelAsset: 'model',
    spoofModelAsset: spoofModelAsset,
  );

  Widget enrollment({int samples = 3}) => EnrollmentScreen(
    modelAsset: 'model',
    config: RecognitionConfig(enrollSamples: samples),
  );

  Future<void> leave(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 1));
    await Harness.settle(tester);
  }

  Future<void> background(WidgetTester tester) async {
    [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ].forEach(tester.binding.handleAppLifecycleStateChanged);
    await Harness.settle(tester);
  }

  Future<void> foreground(WidgetTester tester) async {
    [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ].forEach(tester.binding.handleAppLifecycleStateChanged);
    await Harness.settle(tester);
  }

  /// Real time, which is what the liveness clock runs on.
  Future<void> wait(WidgetTester tester) => tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 1100)),
  );

  FaceBoxPainter? overlay(WidgetTester tester) => tester
      .widgetList<CustomPaint>(find.byType(CustomPaint))
      .map((w) => w.painter)
      .whereType<FaceBoxPainter>()
      .firstOrNull;

  group('returning to the app', () {
    // FaceCameraSession once did not wait for the release it
    // began in the background before it opens the camera again. The late
    // release then stops the new camera, and no frame arrives any more.
    testWidgets('while the camera is still closing keeps it working', (
      tester,
    ) async {
      await open(tester, detection(blink));
      final closing = h.camera.disposing = Completer();
      await background(tester);
      await foreground(tester);
      closing.complete();
      h.camera.disposing = null;
      await Harness.settle(tester);
      await h.frame(tester, [face()]);
      expect(h.detections, 1, reason: '${h.camera.log}');
    });

    // The same bug, by leaving while the camera is still opening.
    testWidgets('while the camera was still opening keeps it working', (
      tester,
    ) async {
      final opening = h.camera.opening = Completer();
      await open(tester, detection(blink));
      await background(tester);
      await foreground(tester);
      opening.complete();
      await Harness.settle(tester);
      await h.frame(tester, [face()]);
      expect(h.detections, 1, reason: '${h.camera.log}');
    });

    testWidgets('a face seen before leaving is not matched afterwards', (
      tester,
    ) async {
      await open(tester, detection(noLiveness));
      h.detecting = Completer();
      await h.frame(tester, [face()]);
      await background(tester);
      await foreground(tester);
      h.detecting!.complete();
      await leave(tester);
      expect(h.interpreter.runs, 0);
      expect(returned, isFalse);
    });

    testWidgets('a detection that failed meanwhile is not reported', (
      tester,
    ) async {
      await open(tester, detection(noLiveness));
      h.detecting = Completer();
      h.detectError = PlatformException(code: 'boom');
      await h.frame(tester, []);
      await background(tester);
      await foreground(tester);
      h.detecting!.complete();
      await Harness.settle(tester);
      expect(find.text('Scanning...'), findsOneWidget);
    });

    testWidgets('a model that loads in the background opens no camera yet', (
      tester,
    ) async {
      for (final states in [
        [AppLifecycleState.inactive, AppLifecycleState.hidden],
        [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ],
      ]) {
        await tester.pumpWidget(const SizedBox());
        h = GapHarness()..install();
        h.loading = Completer();
        await open(tester, detection(noLiveness));
        states.forEach(tester.binding.handleAppLifecycleStateChanged);
        h.loading!.complete();
        await Harness.settle(tester);
        expect(h.camera.log, isEmpty, reason: '$states');
        await foreground(tester);
        expect(h.camera.log, ['create 1']);
      }
    });

    testWidgets('the face box is gone until a face is seen again', (
      tester,
    ) async {
      for (final screen in [detection(blink), enrollment()]) {
        await tester.pumpWidget(const SizedBox());
        h = GapHarness()..install();
        await open(tester, screen);
        await h.frame(tester, [face()]);
        expect(overlay(tester), isNotNull);
        await background(tester);
        await foreground(tester);
        expect(overlay(tester), isNull, reason: '$screen');
      }
    });

    testWidgets('leaves the failure dialog and its verdict in place', (
      tester,
    ) async {
      await open(tester, detection(blink.copyWith(livenessTimeoutSec: 0)));
      await h.frame(tester, [face()]);
      await tester.pump(const Duration(seconds: 1));
      await background(tester);
      await foreground(tester);
      expect(find.text('Liveness Failed'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await leave(tester);
      expect(returned, isTrue);
      expect(result, isNull);
    });
  });

  group('camera', () {
    testWidgets('without a front camera the back one is used as it is', (
      tester,
    ) async {
      h.camera.cameras = const [
        CameraDescription(
          name: 'back',
          lensDirection: CameraLensDirection.back,
          sensorOrientation: 90,
        ),
      ];
      await open(tester, detection(blink));
      await h.frame(tester, [face()]);
      expect((h.lastImage!['metadata'] as Map)['rotation'], 90);
      expect(overlay(tester)!.mirror, isFalse);
    });

    testWidgets('the front camera is preferred and its box mirrored', (
      tester,
    ) async {
      h.camera.cameras = [
        const CameraDescription(
          name: 'back',
          lensDirection: CameraLensDirection.back,
          sensorOrientation: 90,
        ),
        ...h.camera.cameras,
      ];
      await open(tester, detection(blink));
      await h.frame(tester, [face()]);
      expect((h.lastImage!['metadata'] as Map)['rotation'], 270);
      expect(overlay(tester)!.mirror, isTrue);
    });

    for (final (orientation, front, back) in [
      (DeviceOrientation.portraitUp, 270, 90),
      (DeviceOrientation.landscapeLeft, 0, 0),
      (DeviceOrientation.portraitDown, 90, 270),
      (DeviceOrientation.landscapeRight, 180, 180),
    ]) {
      testWidgets('Android frames are turned upright in ${orientation.name}', (
        tester,
      ) async {
        for (final (lens, sensor, expected) in [
          (CameraLensDirection.front, 270, front),
          (CameraLensDirection.back, 90, back),
        ]) {
          await tester.pumpWidget(const SizedBox());
          h = GapHarness()..install();
          h.camera.orientation = orientation;
          h.camera.cameras = [
            CameraDescription(
              name: 'camera',
              lensDirection: lens,
              sensorOrientation: sensor,
            ),
          ];
          await open(tester, detection(blink));
          await h.frame(tester, [face()]);
          expect((h.lastImage!['metadata'] as Map)['rotation'], expected);
          expect(
            overlay(tester)!.imageSize,
            expected % 180 == 0 ? const Size(72, 48) : const Size(48, 72),
          );
        }
      });
    }

    testWidgets('Android: the pixels under the face reach the model', (
      tester,
    ) async {
      const box = Rect.fromLTWH(4, 6, 20, 24);
      await open(tester, detection(noLiveness));
      await h.frame(
        tester,
        [face(box: box)],
        // Upright (x, y) is sensor (71 - y, x), the rows padded.
        image: grayFrame(
          (sx, sy) => box.contains(Offset(sy + .5, 71 - sx + .5)) ? 255 : 0,
          padding: 8,
        ),
      );
      expect((h.lastImage!['metadata'] as Map)['bytes_per_row'], 80);
      expect(h.interpreter.runs, 1);
      expect(_flat(h.interpreter.lastInput!), everyElement(closeTo(1, 1e-6)));
      await leave(tester);
    });

    testWidgets('streams a readable format and leaves the microphone alone', (
      tester,
    ) async {
      for (final (platform, format) in [
        (TargetPlatform.android, ImageFormatGroup.nv21),
        (TargetPlatform.iOS, ImageFormatGroup.bgra8888),
      ]) {
        await tester.pumpWidget(const SizedBox());
        h = GapHarness()..install();
        debugDefaultTargetPlatformOverride = platform;
        await open(tester, detection(blink));
        debugDefaultTargetPlatformOverride = null;
        expect(h.camera.format, format);
        expect(h.camera.settings!.enableAudio, isFalse);
      }
    });

    testWidgets('errors say what the user can do', (tester) async {
      for (final (error, message) in [
        (
          CameraException('CameraAccessDeniedWithoutPrompt', 'x'),
          'Camera permission denied. Allow it in the app settings.',
        ),
        (
          CameraException('CameraAccessRestricted', 'x'),
          'Camera use is restricted on this device.',
        ),
        (CameraException('busy', 'In use'), 'Camera error: In use'),
        (CameraException('busy', null), 'Camera error: busy'),
      ]) {
        await tester.pumpWidget(const SizedBox());
        h = GapHarness()..install();
        h.camera.openError = error;
        await open(tester, detection(noLiveness));
        expect(find.text(message), findsOneWidget);
      }
    });

    for (final (name, screen) in [
      ('detection', () => detection(noLiveness)),
      ('enrollment', () => enrollment(samples: 1)),
    ]) {
      testWidgets('$name reports frames it cannot read, then goes on', (
        tester,
      ) async {
        const message = 'Unsupported camera frame format.';
        await open(tester, screen());
        for (final bad in [
          grayFrame((_, _) => 0, raw: 35),
          grayFrame((_, _) => 0, planes: 2),
        ]) {
          await h.frame(tester, [face()], image: bad);
          expect(find.textContaining(message), findsOneWidget);
          await h.frame(tester, []);
          expect(find.textContaining(message), findsNothing);
        }
        for (var i = 0; i < 5; i++) {
          await h.frame(tester, [face()], image: truncatedFrame());
        }
        expect(find.textContaining(message), findsOneWidget);
        expect(h.interpreter.runs, 0);
        for (var i = 0; i < 5; i++) {
          if (h.camera.open.isNotEmpty) await h.frame(tester, [face()]);
        }
        await leave(tester);
        expect(returned, isTrue);
      });

      testWidgets('$name says so when the model cannot be loaded', (
        tester,
      ) async {
        createRecognizer = (_) async => throw ArgumentError('no such model');
        await open(tester, screen());
        expect(find.textContaining('Could not load the model'), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(h.camera.log, isEmpty);
      });
    }
  });

  group('detection', () {
    testWidgets('with nobody to match says so and opens no camera', (
      tester,
    ) async {
      await open(tester, detection(noLiveness, candidates: []));
      expect(find.text('No candidates provided.'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(h.camera.log, isEmpty);
    });

    testWidgets('asks ML Kit for what the liveness check relies on', (
      tester,
    ) async {
      // Without these ML Kit reports no eyes, smile or tracking id, and nobody
      // could pass, or a swapped face would go unnoticed.
      Map<Object?, Object?>? options;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('google_mlkit_face_detector'),
        (call) async {
          options ??= (call.arguments as Map)['options'] as Map?;
          return <Object?>[];
        },
      );
      await open(tester, detection(blink));
      await h.frame(tester, []);
      expect(options!['enableClassification'], isTrue);
      expect(options!['enableTracking'], isTrue);
    });

    testWidgets('someone below the threshold stays unknown', (tester) async {
      // Similarity to ann: 0.85.
      h.interpreter.output = List.filled(192, 0)
        ..[0] = 0.85
        ..[2] = 0.526783;
      await open(tester, detection(noLiveness.copyWith(matchThreshold: 0.9)));
      await h.frame(tester, [face()]);
      expect(find.text('Unknown (best 85.0%)'), findsOneWidget);
      expect(returned, isFalse);
      h.interpreter.output = unitVector(1);
      await h.frame(tester, [face()]);
      await leave(tester);
      expect((result! as DetectionResult).profile.id, 'bob');
      expect((result! as DetectionResult).similarity, closeTo(1, 1e-9));
    });

    testWidgets('the box disappears with the face', (tester) async {
      await open(tester, detection(blink));
      await h.frame(tester, [face()]);
      expect(overlay(tester)!.rect, const Rect.fromLTWH(8, 12, 32, 40));
      await h.frame(tester, []);
      expect(overlay(tester), isNull);
    });

    testWidgets('all challenges are asked when not randomized', (tester) async {
      await open(
        tester,
        detection(const RecognitionConfig(randomizeLiveness: false)),
      );
      for (final eyes in [0.9, 0.1, 0.9, 0.9, 0.9]) {
        await h.frame(tester, [face(eyes: eyes)]);
      }
      expect(h.interpreter.runs, 0);
      expect(find.text('Please smile'), findsOneWidget);
      await h.frame(tester, [face(smile: 0.9)]);
      await leave(tester);
      expect(returned, isTrue);
    });

    testWidgets('randomized asks a single one, and not always the same', (
      tester,
    ) async {
      final asked = <String>{};
      // Misses one of the two with a chance of 2 in 2^40.
      for (var i = 0; i < 40; i++) {
        await tester.pumpWidget(const SizedBox());
        h = GapHarness()..install();
        returned = false;
        await open(tester, detection(const RecognitionConfig()));
        final blinks = find.text('Blink your eyes').evaluate().isNotEmpty;
        asked.add(blinks ? 'blink' : 'smile');
        for (var i = 0; i < 5; i++) {
          await h.frame(tester, [face()]);
        }
        if (blinks) await h.frame(tester, [face(eyes: 0.1)]);
        await h.frame(tester, [face(smile: blinks ? 0 : 0.9)]);
        await leave(tester);
        expect(returned, isTrue);
      }
      expect(asked, {'blink', 'smile'});
    });

    testWidgets('values exactly at the configured limits are enough', (
      tester,
    ) async {
      final spoof = FakeInterpreter()..output = [0.5, 0.5, 0];
      createSpoofDetector = (asset) =>
          SpoofDetector(modelAsset: asset, applySoftmax: false)
            ..interpreterLoader = (_) async => spoof;
      await open(
        tester,
        detection(
          const RecognitionConfig(
            randomizeLiveness: false,
            requireHeadTurn: true,
            minFaceWidthFraction: 0.5,
            matchThreshold: 1,
            passiveSpoofEnabled: true,
          ),
          spoofModelAsset: 'spoof',
        ),
      );
      const half = Rect.fromLTWH(8, 12, 24, 30);
      for (final seen in [
        face(eyes: 0.65),
        face(eyes: 0.35),
        face(eyes: 0.65),
        face(yaw: 20),
        face(),
      ]) {
        await h.frame(tester, [seen]);
      }
      expect(find.text('Please smile'), findsOneWidget);
      await h.frame(tester, [face(box: half, smile: 0.7)]);
      await leave(tester);
      expect(returned, isTrue);
    });

    testWidgets('a camera error does not replace the failed check', (
      tester,
    ) async {
      await open(tester, detection(blink.copyWith(livenessTimeoutSec: 0)));
      await h.frame(tester, [face()]);
      await tester.pump(const Duration(seconds: 1));
      h.camera.openError = CameraException('busy', 'In use');
      await background(tester);
      await foreground(tester);
      expect(find.text('Liveness check failed'), findsOneWidget);
    });

    testWidgets('eyes that only ever open are not a blink', (tester) async {
      await open(tester, detection(blink));
      await h.frame(tester, [face(eyes: 0.1)]);
      await h.frame(tester, [face()]);
      await h.frame(tester, [face()]);
      expect(h.interpreter.runs, 0);
    });

    testWidgets('a head turn to either side is not a straight head', (
      tester,
    ) async {
      const turn = RecognitionConfig(
        requireBlink: false,
        requireSmile: false,
        requireHeadTurn: true,
      );
      for (final yaw in [30.0, -30.0]) {
        await tester.pumpWidget(const SizedBox());
        h = GapHarness()..install();
        await open(tester, detection(turn));
        await h.frame(tester, [face(yaw: yaw)]);
        await h.frame(tester, [face(yaw: -yaw)]);
        expect(h.interpreter.runs, 0);
        expect(find.text('Look straight ahead'), findsOneWidget);
      }
    });

    group('a passed liveness check', () {
      Future<void> passWithout(WidgetTester tester, int missed) async {
        await open(
          tester,
          detection(blink.copyWith(minFaceWidthFraction: 0.5)),
        );
        // ML Kit does not always give an id.
        for (final eyes in [0.9, 0.1, 0.9]) {
          await h.frame(tester, [face(box: tiny, eyes: eyes, id: null)]);
        }
        expect(find.text('Move a bit closer'), findsOneWidget);
        for (var i = 0; i < missed; i++) {
          await h.frame(tester, []);
        }
      }

      testWidgets('survives a few missed frames, repeatedly', (tester) async {
        await passWithout(tester, 4);
        await h.frame(tester, [face(box: tiny, id: null)]);
        for (var i = 0; i < 4; i++) {
          await h.frame(tester, []);
        }
        await h.frame(tester, [face(id: null)]);
        await leave(tester);
        expect(returned, isTrue);
      });

      testWidgets('is dropped once the person is gone', (tester) async {
        await passWithout(tester, 5);
        await h.frame(tester, [face(id: null)]);
        expect(h.interpreter.runs, 0);
        expect(find.text('Blink your eyes'), findsOneWidget);
      });
    });

    testWidgets('swapping faces does not buy more time', (tester) async {
      await open(tester, detection(blink.copyWith(livenessTimeoutSec: 1)));
      await h.frame(tester, [face()]);
      await wait(tester);
      await h.frame(tester, [face(id: 2)]);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Liveness Failed'), findsOneWidget);
    });

    testWidgets('Retry gives the full time again', (tester) async {
      await open(tester, detection(blink.copyWith(livenessTimeoutSec: 1)));
      await h.frame(tester, [face()]);
      await wait(tester);
      await h.frame(tester, [face()]);
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text('Retry'));
      await leave(tester);
      for (final eyes in [0.9, 0.1, 0.9]) {
        await h.frame(tester, [face(eyes: eyes)]);
      }
      await leave(tester);
      expect(find.text('Liveness Failed'), findsNothing);
      expect((result! as DetectionResult).profile.id, 'ann');
    });

    testWidgets('tapping beside the failure dialog does not dismiss it', (
      tester,
    ) async {
      await open(tester, detection(blink.copyWith(livenessTimeoutSec: 0)));
      await h.frame(tester, [face()]);
      await tester.pump(const Duration(seconds: 1));
      await tester.tapAt(const Offset(5, 300));
      await leave(tester);
      expect(find.text('Liveness Failed'), findsOneWidget);
      expect(returned, isFalse);
    });

    group('anti-spoofing', () {
      final config = noLiveness.copyWith(passiveSpoofEnabled: true);

      testWidgets('a model that fails to load shows the warning', (
        tester,
      ) async {
        createSpoofDetector = (asset) =>
            SpoofDetector(modelAsset: asset)
              ..interpreterLoader = (_) async => throw StateError('missing');
        await open(tester, detection(config, spoofModelAsset: 'spoof'));
        expect(find.textContaining('Anti-spoof model not available'), findsOne);
      });

      testWidgets('leaving while its model loads frees it', (tester) async {
        final model = FakeInterpreter()..output = [0, 1, 0];
        final loading = Completer<void>();
        createSpoofDetector = (asset) =>
            SpoofDetector(modelAsset: asset)
              ..interpreterLoader = (_) async {
                await loading.future;
                return model;
              };
        await open(tester, detection(config, spoofModelAsset: 'spoof'));
        await tester.pumpWidget(const SizedBox());
        loading.complete();
        await Harness.settle(tester);
        expect(model.closed, isTrue);
        expect(h.camera.log, isEmpty);
      });
    });
  });

  group('enrollment', () {
    Future<void> hold(
      WidgetTester tester, {
      double yaw = 0,
      double pitch = 0,
      int frames = 5,
      int? id = 1,
    }) async {
      for (var i = 0; i < frames; i++) {
        await h.frame(tester, [face(yaw: yaw, pitch: pitch, id: id)]);
      }
    }

    Future<void> flash(WidgetTester tester) async {
      await tester.pump(const Duration(milliseconds: 400));
      await Harness.settle(tester);
    }

    testWidgets('walks through all five poses', (tester) async {
      await open(tester, enrollment(samples: 9));
      for (final (i, (yaw, pitch, next)) in [
        (0.0, 0.0, 'Turn your head right'),
        (-16.0, 0.0, 'Turn your head left'),
        (16.0, 0.0, 'Tilt your head up'),
        (0.0, 13.0, 'Tilt your head down'),
      ].indexed) {
        await hold(tester, yaw: yaw, pitch: pitch);
        await flash(tester);
        expect(find.text('${i + 1}/5  •  $next'), findsOneWidget);
      }
      await hold(tester, pitch: 13);
      expect(h.interpreter.runs, 4);
      await hold(tester, pitch: -13);
      await flash(tester);
      await leave(tester);
      expect((result! as EnrollmentResult).templates, hasLength(5));
    });

    testWidgets('fills one dot per captured pose', (tester) async {
      int filled() => tester
          .widgetList<Container>(find.byType(Container))
          .map((c) => c.decoration)
          .whereType<BoxDecoration>()
          .where((d) => d.shape == BoxShape.circle && d.color == Colors.green)
          .length;
      await open(tester, enrollment());
      expect(filled(), 0);
      await hold(tester);
      await flash(tester);
      expect(filled(), 1);
    });

    testWidgets('asks for at least one pose', (tester) async {
      await open(tester, enrollment(samples: 0));
      await hold(tester);
      await flash(tester);
      await leave(tester);
      expect((result! as EnrollmentResult).templates, hasLength(1));
    });

    testWidgets('a tilted or half-turned head is not the front view', (
      tester,
    ) async {
      await open(tester, enrollment());
      await hold(tester, pitch: 15);
      await hold(tester, yaw: 10);
      expect(h.interpreter.runs, 0);
      expect(find.textContaining('Look straight ahead'), findsOneWidget);
    });

    for (final (name, message, interrupt) in [
      (
        'the face is lost',
        'Position your face in the frame',
        (WidgetTester t) => h.frame(t, []),
      ),
      (
        'the face is too far away',
        'Move a bit closer',
        (WidgetTester t) => h.frame(t, [face(box: tiny)]),
      ),
      (
        'the pose changes',
        'Look straight ahead',
        (WidgetTester t) => h.frame(t, [face(yaw: 30)]),
      ),
      (
        'a frame fails',
        'Unsupported camera frame format.',
        (WidgetTester t) =>
            h.frame(t, [face()], image: grayFrame((_, _) => 0, raw: 35)),
      ),
    ]) {
      testWidgets('the pose has to be held anew when $name', (tester) async {
        await open(tester, enrollment(samples: 1));
        await hold(tester, frames: 4);
        await interrupt(tester);
        expect(find.textContaining(message), findsOneWidget);
        await hold(tester, frames: 4);
        expect(h.interpreter.runs, 0);
        await hold(tester, frames: 1);
        expect(h.interpreter.runs, 1);
        await flash(tester);
        await leave(tester);
        expect(returned, isTrue);
      });
    }

    testWidgets('the pose has to be held anew by another person', (
      tester,
    ) async {
      await open(tester, enrollment(samples: 1));
      await hold(tester, frames: 4);
      await hold(tester, frames: 4, id: 2);
      expect(h.interpreter.runs, 0);
      await hold(tester, frames: 1, id: 2);
      expect(h.interpreter.runs, 1);
      await flash(tester);
    });

    testWidgets('the pose has to be held anew after the background', (
      tester,
    ) async {
      await open(tester, enrollment(samples: 1));
      await hold(tester, frames: 4);
      await background(tester);
      await foreground(tester);
      await hold(tester, frames: 4);
      expect(h.interpreter.runs, 0);
      await hold(tester, frames: 1);
      expect(h.interpreter.runs, 1);
      await flash(tester);
    });

    testWidgets('a permission granted later starts it', (tester) async {
      h.camera.openError = CameraException('CameraAccessDenied', 'no');
      await open(tester, enrollment());
      expect(find.textContaining('permission denied'), findsOneWidget);
      h.camera.openError = null;
      await background(tester);
      await foreground(tester);
      expect(find.text('0/3  •  Look straight ahead'), findsOneWidget);
    });

    testWidgets('releases the camera before it returns', (tester) async {
      await open(tester, enrollment(samples: 1));
      h.camera.disposing = Completer();
      await hold(tester);
      await flash(tester);
      await leave(tester);
      expect(returned, isFalse);
      h.camera.disposing!.complete();
      await leave(tester);
      expect(returned, isTrue);
      await leave(tester);
      expect(h.interpreter.closed, isTrue);
    });

    testWidgets('leaving during the capture flash is harmless', (tester) async {
      await open(tester, enrollment(samples: 1));
      await hold(tester);
      await tester.pumpWidget(const SizedBox());
      await flash(tester);
      expect(tester.takeException(), isNull);
      expect(h.camera.open, isEmpty);
      expect(h.interpreter.closed, isTrue);
    });

    for (final (name, box, left, right) in [
      (
        'is a margin wider than the face',
        const Rect.fromLTWH(14, 20, 20, 16),
        9,
        38,
      ),
      ('moves inwards at an edge', const Rect.fromLTWH(28, 20, 20, 16), 18, 47),
      ('of a tall face is not cut', const Rect.fromLTWH(14, 20, 16, 20), 7, 36),
      (
        'is at most as wide as the frame',
        const Rect.fromLTWH(4, 12, 40, 40),
        0,
        47,
      ),
    ]) {
      testWidgets('the photo $name', (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        await open(tester, enrollment(samples: 1));
        for (var i = 0; i < 5; i++) {
          await h.frame(tester, [
            face(box: box),
          ], image: bgraFrame((x, y) => x * 5));
        }
        await flash(tester);
        debugDefaultTargetPlatformOverride = null;
        await leave(tester);
        final photo = img.decodeJpg((result! as EnrollmentResult).photoJpg!)!;
        expect([photo.width, photo.height], [240, 240]);
        expect(photo.getPixel(0, 120).r, closeTo(left * 5, 6));
        expect(photo.getPixel(239, 120).r, closeTo(right * 5, 6));
      });
    }

    testWidgets('the photo is the front view, not a later pose', (
      tester,
    ) async {
      await open(tester, enrollment(samples: 2));
      for (final (yaw, luma) in [(0.0, 200), (-20.0, 50)]) {
        for (var i = 0; i < 5; i++) {
          await h.frame(tester, [
            face(yaw: yaw),
          ], image: grayFrame((_, _) => luma));
        }
        await flash(tester);
      }
      await leave(tester);
      final photo = img.decodeJpg((result! as EnrollmentResult).photoJpg!)!;
      expect(photo.getPixel(120, 120).r, closeTo(200, 6));
    });
  });

  group('FaceRecognitionKit', () {
    testWidgets('enroll opens the screen as configured', (tester) async {
      late FaceRecognizerRequest request;
      final create = createRecognizer;
      createRecognizer = (r) {
        request = r;
        return create(r);
      };
      final bytes = Uint8List(3);
      await openWith(
        tester,
        (context) => FaceRecognitionKit.enroll(
          context,
          config: const RecognitionConfig(enrollSamples: 1),
          modelAsset: 'asset',
          modelBytes: bytes,
          title: 'Join',
          accentColor: const Color(0xFF123456),
        ),
      );
      expect(request.modelAsset, 'asset');
      expect(request.modelBytes, same(bytes));
      expect(
        tester.widget<Text>(find.text('Join')).style!.color,
        const Color(0xFF123456),
      );
      for (var i = 0; i < 5; i++) {
        await h.frame(tester, [face()]);
      }
      await tester.pump(const Duration(milliseconds: 400));
      await leave(tester);
      expect((result! as EnrollmentResult).templates, [unitVector(0)]);
    });

    testWidgets('detect opens the screen as configured', (tester) async {
      late FaceRecognizerRequest request;
      final create = createRecognizer;
      createRecognizer = (r) {
        request = r;
        return create(r);
      };
      String? spoofAsset;
      createSpoofDetector = (asset) {
        spoofAsset = asset;
        return SpoofDetector(modelAsset: asset)
          ..interpreterLoader = (_) async => throw StateError('none');
      };
      final bytes = Uint8List(3);
      await openWith(
        tester,
        (context) => FaceRecognitionKit.detect(
          context,
          candidates: [person('ann', 0)],
          config: noLiveness.copyWith(passiveSpoofEnabled: true),
          modelAsset: 'asset',
          modelBytes: bytes,
          spoofModelAsset: 'spoof',
          title: 'Door',
          accentColor: const Color(0xFF123456),
        ),
      );
      expect(request.modelAsset, 'asset');
      expect(request.modelBytes, same(bytes));
      expect(spoofAsset, 'spoof');
      expect(
        tester.widget<Text>(find.text('Door')).style!.color,
        const Color(0xFF123456),
      );
      await h.frame(tester, [face()]);
      await leave(tester);
      expect((result! as DetectionResult).profile.id, 'ann');
    });
  });

  group('SpoofDetector', () {
    final frame = img.Image(width: 100, height: 100)
      ..clear(img.ColorRgb8(255, 255, 255));
    const box = Rect.fromLTWH(40, 40, 20, 20);

    SpoofDetector detector(
      List<double> scores, {
      bool softmax = true,
      double scale = 1,
      double shift = 0,
      FakeInterpreter? interpreter,
    }) => SpoofDetector.withInterpreter(
      (interpreter ?? FakeInterpreter())..output = scores,
      applySoftmax: softmax,
      normScale: scale,
      normShift: shift,
    );

    test('very confident models do not overflow', () {
      expect(detector([0, 1000, 0]).liveProbability(frame, box), 1);
      expect(detector([1000, 0, 0]).liveProbability(frame, box), 0);
    });

    test('the probability stays within 0 and 1', () {
      for (final (score, expected) in [(1.5, 1), (-0.5, 0), (0.25, 0.25)]) {
        expect(
          detector([0, score, 0], softmax: false).liveProbability(frame, box),
          expected,
        );
      }
    });

    test('pixels are scaled, then shifted down', () {
      final fake = FakeInterpreter();
      detector(
        [0, 1, 0],
        scale: 2,
        shift: 1,
        interpreter: fake,
      ).liveProbability(frame, box);
      expect(_flat(fake.lastInput!), everyElement(1));
      detector(
        [0, 1, 0],
        scale: 2,
        shift: 1,
        interpreter: fake,
      ).liveProbability(img.Image(width: 100, height: 100), box);
      expect(_flat(fake.lastInput!), everyElement(-1));
    });

    test('the margin follows the longer side of the face', () {
      final fake = FakeInterpreter();
      final ramp = img.Image(width: 100, height: 100);
      for (final p in ramp) {
        p.setRgb(p.x, p.y, 0);
      }
      detector(
        [0, 1, 0],
        interpreter: fake,
      ).liveProbability(ramp, const Rect.fromLTWH(45, 40, 10, 20));
      final reds = [
        for (final (i, v) in _flat(fake.lastInput!).indexed)
          if (i % 3 == 0) (v * 255).round(),
      ];
      // 2.7 * 20 px around the centre at 50.
      expect(reds.first, 23);
      expect(reds.last, 76);
    });
  });

  test('identify uses its threshold instead of the configured one', () {
    final recognizer = FaceRecognizer.withInterpreter(
      FakeInterpreter(),
      config: const RecognitionConfig(matchThreshold: 0.6),
    );
    bool matches({double? threshold}) => recognizer
        .identify(
          [1, 1],
          [
            const FaceProfile(
              id: 'a',
              name: '',
              photoPath: '',
              templates: [
                [1, 0],
              ],
            ),
          ],
          threshold: threshold,
        )
        .matched;
    expect(matches(), isTrue);
    expect(matches(threshold: 0.8), isFalse);
  });

  group('FaceRecognitionUtil', () {
    test('NV21 blue chroma raises blue and lowers green', () {
      final data = CameraImageData(
        format: const CameraImageFormat(ImageFormatGroup.nv21, raw: 17),
        width: 2,
        height: 2,
        planes: [
          CameraImagePlane(
            bytes: Uint8List.fromList([100, 100, 100, 100, 128, 178]),
            bytesPerRow: 2,
          ),
        ],
      );
      final out = FaceRecognitionUtil.cameraImageToImage(
        CameraImage.fromPlatformInterface(data),
      )!;
      final p = out.getPixel(1, 1);
      expect([p.r, p.g, p.b], [100, 83, 187]);
    });

    test('a box that only touches the frame has no face in it', () {
      final frame = img.Image(width: 50, height: 50);
      for (final box in const [
        Rect.fromLTRB(-20, 10, 0, 30),
        Rect.fromLTRB(10, -20, 30, 0),
        Rect.fromLTRB(50, 10, 70, 30),
        Rect.fromLTRB(10, 50, 30, 70),
      ]) {
        expect(
          () => FaceRecognitionUtil.cropFace(frame, box),
          throwsArgumentError,
          reason: '$box',
        );
      }
    });
  });

  group('FaceProfileStore', () {
    late Directory docs;

    setUp(() {
      docs = Directory.systemTemp.createTempSync('r2_gaps');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => docs.path,
          );
    });
    tearDown(() => docs.deleteSync(recursive: true));

    test('tells whether it is loaded and empty', () async {
      final store = FaceProfileStore();
      expect([store.isLoaded, store.isEmpty], [false, true]);
      await store.load();
      expect([store.isLoaded, store.isEmpty], [true, true]);
      await store.add(person('ann', 0));
      expect(store.isEmpty, isFalse);
    });

    test(
      'a duplicate exactly at the threshold counts, the best wins',
      () async {
        final store = FaceProfileStore();
        await store.add(
          FaceProfile(
            id: 'near',
            name: '',
            photoPath: '',
            templates: [
              [1, 0.1],
            ],
          ),
        );
        await store.add(
          FaceProfile(
            id: 'same',
            name: '',
            photoPath: '',
            templates: [
              [1, 0],
            ],
          ),
        );
        expect(
          store.findDuplicate([
            [1, 0],
          ], 1)?.id,
          'same',
        );
      },
    );

    test('a failed write leaves no copy of the faces behind', () async {
      final store = FaceProfileStore();
      // A directory in the way of the file.
      Directory(
        '${docs.path}/face_profiles.json/x',
      ).createSync(recursive: true);
      await expectLater(
        store.add(person('ann', 0)),
        throwsA(isA<FileSystemException>()),
      );
      expect(docs.listSync(), hasLength(1));
    });

    test('unreadable templates are backed up before they are lost', () async {
      const content = '[{"id":"ann","name":"Ann","templates":"x"}]';
      File('${docs.path}/face_profiles.json').writeAsStringSync(content);
      await FaceProfileStore().add(person('bob', 0));
      expect(
        File('${docs.path}/face_profiles.json.corrupt').readAsStringSync(),
        content,
      );
    });

    test('a photo that is still where it was is not swapped', () async {
      final own = File('${docs.path}/other/faces/ann.jpg')
        ..createSync(recursive: true);
      File('${docs.path}/faces/ann.jpg').createSync(recursive: true);
      await FaceProfileStore().add(
        person('ann', 0).copyWith(photoPath: own.path),
      );
      final store = FaceProfileStore();
      await store.load();
      expect(store.byId('ann')!.photoPath, own.path);
    });

    test('updating somebody never deletes a photo', () async {
      final photo = File('${docs.path}/faces/ann.jpg')
        ..createSync(recursive: true);
      final store = FaceProfileStore();
      final ann = person('ann', 0).copyWith(photoPath: photo.path);
      await store.add(ann);
      await store.update(ann.copyWith(photoPath: ''));
      expect(photo.existsSync(), isTrue);
    });
  });
}

/// Every number of a model input, whatever its nesting.
List<num> _flat(Object input) {
  final flat = <num>[];
  void walk(Object? value) =>
      value is List ? value.forEach(walk) : flat.add(value! as num);
  walk(input);
  return flat;
}
