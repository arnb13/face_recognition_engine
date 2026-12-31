// The camera passing between screens, and which photos may be deleted.
import 'dart:async';
import 'dart:io';

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:face_recognition_engine/src/ui/face_camera_session.dart';
import 'package:face_recognition_engine/src/ui/face_overlay_painter.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

import 'screen_harness.dart';

/// One physical camera, as on a phone: only the newest one opened delivers.
class PhoneCamera extends FakeCamera {
  final errors = StreamController<CameraErrorEvent>.broadcast();
  final Map<int, Completer<void>> initializing = {};
  int _last = 0;

  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) => errors.stream;

  @override
  Future<int> createCameraWithSettings(
    CameraDescription description,
    MediaSettings settings,
  ) async =>
      _last = await super.createCameraWithSettings(description, settings);

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async => await initializing[cameraId]?.future;

  bool get live => streaming && open.contains(_last);
}

class OneScore extends FakeInterpreter {
  OneScore(double score) {
    output = [score];
  }
}

Widget detection(
  String title, {
  RecognitionConfig config = const RecognitionConfig(requireSmile: false),
}) => DetectionScreen(
  title: title,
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('screens', () {
    late Harness h;
    late PhoneCamera camera;
    final navigator = GlobalKey<NavigatorState>();

    setUp(() {
      h = Harness()..camera = camera = PhoneCamera();
      h.install();
      createRecognizer = (_) async {
        await h.loading?.future;
        return FaceRecognizer.withInterpreter(FakeInterpreter());
      };
    });

    void check(String name, Future<void> Function(WidgetTester) body) =>
        testWidgets(name, (t) async {
          await t.pumpWidget(
            MaterialApp(navigatorKey: navigator, home: const Text('home')),
          );
          try {
            await body(t);
          } finally {
            await t.pumpWidget(const SizedBox());
            await Harness.settle(t);
          }
        });

    Future<void> transition(WidgetTester t) async {
      await Harness.settle(t);
      await t.pump(const Duration(seconds: 1));
      await Harness.settle(t);
    }

    Future<void> push(WidgetTester t, String title) async {
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(builder: (_) => detection(title)),
        ),
      );
      await transition(t);
    }

    check('a camera stuck opening does not block later screens', (t) async {
      camera.initializing[1] = Completer();
      await push(t, 'A');
      navigator.currentState!.pop();
      await transition(t);
      await push(t, 'B');
      await t.pump(const Duration(seconds: 30));
      await Harness.settle(t);
      expect(camera.log, contains('create 2'));
      expect(find.text('Blink your eyes'), findsOneWidget);
      camera.initializing[1]!.complete();
      await Harness.settle(t);
    });

    check('returning to a screen gives it its camera back', (t) async {
      await push(t, 'A');
      await push(t, 'B');
      expect(camera.live, isTrue);
      navigator.currentState!.pop();
      await transition(t);
      expect(find.text('A'), findsOneWidget);
      expect(camera.live, isTrue, reason: 'A is frozen');
      await h.frame(t, [face()]);
      expect(h.detections, 1);
    });

    check('a covered screen does not take the camera away', (t) async {
      final slow = h.loading = Completer();
      await push(t, 'A');
      h.loading = null;
      await push(t, 'B');
      slow.complete();
      await transition(t);
      expect(find.text('B'), findsOneWidget);
      await h.frame(t, [face()]);
      expect(
        find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is FaceBoxPainter,
        ),
        findsOneWidget,
        reason: 'B, on top, is frozen',
      );
    });

    testWidgets('a match under a dialog in an app built on pages', (t) async {
      const matching = RecognitionConfig(livenessEnabled: false);
      final screen = detection('A', config: matching);
      final pages = [
        const MaterialPage<Object?>(key: ValueKey('home'), child: Text('home')),
        MaterialPage<Object?>(key: const ValueKey('A'), child: screen),
      ];
      // What go_router and other Navigator 2 apps do.
      Future<void> build() async {
        await t.pumpWidget(
          MaterialApp(
            home: Navigator(
              key: navigator,
              pages: List.of(pages),
              onDidRemovePage: pages.remove,
            ),
          ),
        );
        await transition(t);
      }

      await build();
      camera.disposing = Completer();
      await h.frame(t, [face()]);
      unawaited(
        showDialog<void>(
          context: t.element(find.byType(Scaffold)),
          useRootNavigator: false,
          builder: (_) => const Text('host'),
        ),
      );
      await t.pump();
      camera.disposing!.complete();
      camera.disposing = null;
      await transition(t);
      navigator.currentState!.pop();
      await transition(t);
      await transition(t);
      await build(); // Any later change of the app's pages.
      final reopened = camera.log.contains('create 2');
      await t.pumpWidget(const SizedBox());
      await Harness.settle(t);
      expect(pages, hasLength(1), reason: 'the app was not told');
      expect(reopened, isFalse, reason: 'the finished screen came back');
    });

    check('three screens in a row never have two cameras open', (t) async {
      await push(t, 'A');
      final first = camera.disposing = Completer();
      await push(t, 'B');
      await push(t, 'C');
      camera.disposing = null;
      first.complete();
      await transition(t);
      expect(camera.open, hasLength(1));
      expect(camera.live, isTrue);
      await h.frame(t, [face()]);
      expect(h.detections, 1);
    });

    check('leaving at any moment while the camera opens is harmless', (
      t,
    ) async {
      for (var pumps = 0; pumps < 12; pumps++) {
        final opening = camera.initializing[pumps + 1] = Completer();
        await push(t, 'A');
        opening.complete();
        for (var i = 0; i < pumps; i++) {
          await Future<void>.value();
        }
        await t.pumpWidget(const SizedBox());
        await Harness.settle(t);
        expect(t.takeException(), isNull, reason: 'after $pumps turns');
        expect(camera.open, isEmpty, reason: 'after $pumps turns');
        await t.pumpWidget(
          MaterialApp(navigatorKey: navigator, home: const Text('home')),
        );
      }
    });

    check('an error while the camera opens is reported', (t) async {
      final opening = camera.initializing[1] = Completer();
      await push(t, 'A');
      camera.errors.add(const CameraErrorEvent(1, 'camera in use'));
      await Harness.settle(t);
      opening.complete();
      await Harness.settle(t);
      expect(find.textContaining('camera in use'), findsOneWidget);
    });
  });

  group('photos', () {
    late Directory docs;
    late FaceProfileStore store;

    setUp(() {
      docs = Directory.systemTemp.createTempSync('r3_review');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => docs.path,
          );
      store = FaceProfileStore();
    });
    tearDown(() => docs.deleteSync(recursive: true));

    final image = img.Image(width: 8, height: 8);
    FaceProfile ann(String photo) => FaceProfile(
      id: 'ann',
      name: 'Ann',
      photoPath: photo,
      templates: const [
        [1, 0],
      ],
    );
    void damaged(String content) =>
        File('${docs.path}/face_profiles.json').writeAsStringSync(content);

    test('update with the photo path from before an iOS app update', () async {
      final photo = await FaceProfileStore.savePhoto(image, 'ann');
      await store.add(ann(photo));
      // The app's own copy of the profile still names the old container.
      await store.update(ann('/old/Documents/faces/ann.jpg'));
      expect(File(photo).existsSync(), isTrue);
    });

    test('update with another spelling of the same photo path', () async {
      final photo = await FaceProfileStore.savePhoto(image, 'ann');
      await store.add(ann(photo));
      await store.update(ann('${docs.path}/faces/../faces/ann.jpg'));
      expect(File(photo).existsSync(), isTrue);
    });

    test('update from an outdated profile keeps the only photo', () async {
      final old = ann(await FaceProfileStore.savePhoto(image, 'ann'));
      await store.add(old);
      final newer = await FaceProfileStore.savePhoto(image, 'ann-2');
      await store.mergeInto(old, newTemplates: [], photoPath: newer);
      await store.update(old.copyWith(name: 'Anna'));
      expect(File(newer).existsSync(), isTrue, reason: 'no photo is left');
    });

    test('a new photo leaves the old one if another store uses it', () async {
      final photo = await FaceProfileStore.savePhoto(image, 'ann');
      final staff = FaceProfileStore(fileName: 'staff.json');
      await staff.add(ann(photo));
      await store.add(ann(photo));
      final newer = await FaceProfileStore.savePhoto(image, 'ann-2');
      await store.mergeInto(ann(photo), newTemplates: [], photoPath: newer);
      expect(File(staff.byId('ann')!.photoPath).existsSync(), isTrue);
    });

    test('clear leaves a photo saved after it was called', () async {
      damaged('[{"photoPath":"/old/faces/ann.jpg"');
      Directory('${docs.path}/faces').createSync();
      File('${docs.path}/faces/ann.jpg').writeAsStringSync('old');
      final cleared = store.clear();
      final photo = await FaceProfileStore.savePhoto(image, 'ann');
      final added = store.add(ann(photo));
      await cleared;
      await added;
      expect(File(photo).existsSync(), isTrue);
    });

    test('clear finds the photos after a damaged path', () async {
      final photo = await FaceProfileStore.savePhoto(image, 'ann');
      damaged(
        r'[{"photoPath":"/x/faces/b\qob.jpg"},'
        '{"photoPath":"/old/faces/ann.jpg"',
      );
      await store.clear();
      expect(File(photo).existsSync(), isFalse);
    });

    test('clear with the store file in a subfolder', () async {
      Directory('${docs.path}/sub').createSync();
      final nested = FaceProfileStore(fileName: 'sub/a.json');
      final photo = await FaceProfileStore.savePhoto(image, 'ann');
      File(
        '${docs.path}/sub/a.json',
      ).writeAsStringSync('[{"photoPath":"/old/faces/ann.jpg"');
      await nested.clear();
      expect(File(photo).existsSync(), isFalse);
    });
  });

  test('a one-output model does not call everybody live', () async {
    final detector = SpoofDetector(modelAsset: 'x', numClasses: 1)
      ..interpreterLoader = (_) async => OneScore(-8);
    await detector.load();
    final live = detector.liveProbability(
      img.Image(width: 9, height: 9),
      const Rect.fromLTWH(1, 1, 5, 5),
    );
    // Either unavailable, which the screen warns about, or a real score.
    expect(live ?? 0, lessThan(0.5));
  });
}
