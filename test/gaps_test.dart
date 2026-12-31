// Behaviour that mutation testing showed no other test pins down.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:face_recognition_engine/src/ui/face_camera_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

import 'screen_harness.dart';

const noLiveness = RecognitionConfig(livenessEnabled: false);
const blink = RecognitionConfig(requireSmile: false);
const smile = RecognitionConfig(requireBlink: false);
const turn = RecognitionConfig(
  requireBlink: false,
  requireSmile: false,
  requireHeadTurn: true,
);

/// Too small to be matched when `minFaceWidthFraction` is 0.5.
const tiny = Rect.fromLTWH(8, 12, 4, 4);

/// A camera whose opening and closing can be made to fail.
class FlakyCamera extends FakeCamera {
  /// When set, the next camera to open waits for it, and fails if it does.
  Completer<void>? opening;
  bool closeFails = false;
  final errors = StreamController<CameraErrorEvent>.broadcast();

  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) => errors.stream;

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {
    final wait = opening;
    opening = null;
    await wait?.future;
  }

  @override
  Future<void> dispose(int cameraId) async {
    await super.dispose(cameraId);
    if (closeFails) throw CameraException('dispose', 'the camera is gone');
  }
}

class CloseCountingSpoofModel extends FakeInterpreter {
  CloseCountingSpoofModel() {
    output = [0, 9, 0];
  }
}

FaceProfile person(String id, {String photo = '', List<double>? template}) =>
    FaceProfile(
      id: id,
      name: id,
      photoPath: photo,
      templates: [template ?? unitVector(0)],
    );

Widget detection(RecognitionConfig config, {String? spoofModelAsset}) =>
    DetectionScreen(
      candidates: [person('ann')],
      config: config,
      modelAsset: 'model',
      spoofModelAsset: spoofModelAsset,
    );

Widget enrollment({int samples = 3}) => EnrollmentScreen(
  modelAsset: 'model',
  config: RecognitionConfig(enrollSamples: samples),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('screens', () {
    late Harness h;
    late FlakyCamera camera;
    Object? result;
    late bool returned;

    setUp(() {
      camera = FlakyCamera();
      h = Harness()
        ..camera = camera
        ..install();
      // Every screen frees its own model.
      createRecognizer = (_) async =>
          FaceRecognizer.withInterpreter(FakeInterpreter());
      result = null;
      returned = false;
    });

    /// Closes the screens inside the test, so nothing leaks into the next one.
    void check(
      String name,
      Future<void> Function(WidgetTester t) body, {
      bool skip = false,
    }) => testWidgets(name, (t) async {
      try {
        await body(t);
      } finally {
        await t.pumpWidget(const SizedBox());
        await Harness.settle(t);
      }
    }, skip: skip);

    NavigatorState nav(WidgetTester t) =>
        t.state<NavigatorState>(find.byType(Navigator).first);

    /// Lets a route transition finish.
    Future<void> leave(WidgetTester t) async {
      await t.pump(const Duration(seconds: 1));
      await Harness.settle(t);
    }

    Route<Object?> page(Widget screen) =>
        MaterialPageRoute<Object?>(builder: (_) => screen);

    Future<void> open(WidgetTester t, Widget screen) async {
      await t.pumpWidget(const MaterialApp(home: Text('home')));
      unawaited(
        nav(t).push<Object?>(page(screen)).then((r) {
          result = r;
          returned = true;
        }),
      );
      await t.pump();
      await leave(t);
    }

    Future<void> background(WidgetTester t) async {
      [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ].forEach(t.binding.handleAppLifecycleStateChanged);
      await Harness.settle(t);
    }

    Future<void> foreground(WidgetTester t) async {
      [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ].forEach(t.binding.handleAppLifecycleStateChanged);
      await Harness.settle(t);
    }

    Future<void> show(WidgetTester t, List<Map<String, dynamic>> frames) async {
      for (final seen in frames) {
        await h.frame(t, [seen]);
      }
    }

    Future<void> hold(WidgetTester t, {double yaw = 0, int frames = 5}) =>
        show(t, List.filled(frames, face(yaw: yaw)));

    /// The pause that shows a pose was captured.
    Future<void> flash(WidgetTester t) async {
      await t.pump(const Duration(milliseconds: 400));
      await Harness.settle(t);
    }

    group('the one camera', () {
      check('is not opened for a screen left while it waited', (t) async {
        await open(t, detection(blink));
        final closing = camera.disposing = Completer();
        unawaited(nav(t).push(page(detection(blink))));
        await Harness.settle(t);
        await leave(t);
        nav(t).pop();
        await leave(t);
        await leave(t);
        nav(t).pop();
        await leave(t);
        await leave(t);
        closing.complete();
        camera.disposing = null;
        await leave(t);
        expect(camera.log, ['create 1', 'dispose 1']);
        expect(camera.open, isEmpty);
      });

      check('is handed over along several screens in a row', (t) async {
        await open(t, detection(blink));
        for (var i = 0; i < 2; i++) {
          unawaited(nav(t).pushReplacement(page(detection(blink))));
          await Harness.settle(t);
          await leave(t);
          await leave(t);
        }
        unawaited(nav(t).push(page(detection(blink))));
        await Harness.settle(t);
        await leave(t);
        expect(camera.log, [
          'create 1',
          'dispose 1',
          'create 2',
          'dispose 2',
          'create 3',
          'dispose 3',
          'create 4',
        ]);
        await h.frame(t, [face()]);
        expect(h.detections, 1);
      });

      check('returns to the screen below once the one above closes', (t) async {
        await open(t, detection(blink));
        unawaited(nav(t).push(page(detection(blink))));
        await Harness.settle(t);
        await leave(t);
        nav(t).pop();
        await leave(t);
        await leave(t);
        await h.frame(t, [face()]);
        expect(h.detections, 1, reason: '${camera.log}');
      });

      check('that cannot be closed does not block the next screen', (t) async {
        camera.closeFails = true;
        await open(t, detection(noLiveness));
        await h.frame(t, [face()]);
        await leave(t);
        expect(result, isA<DetectionResult>());
        returned = false;
        await open(t, detection(noLiveness));
        await h.frame(t, [face()]);
        await leave(t);
        expect(returned, isTrue);
      });

      check('failing to open while away does not stop the retry', (t) async {
        final opening = camera.opening = Completer();
        await open(t, detection(blink));
        await background(t);
        await foreground(t);
        opening.completeError(CameraException('busy', 'In use'));
        await Harness.settle(t);
        expect(find.textContaining('In use'), findsNothing);
        await h.frame(t, [face()]);
        expect(h.detections, 1, reason: '${camera.log}');
      });

      check('is let go when opening it fails', (t) async {
        final opening = camera.opening = Completer();
        await open(t, detection(blink));
        opening.completeError(CameraException('busy', 'In use'));
        await Harness.settle(t);
        expect(find.text('Camera error: In use'), findsOneWidget);
        expect(camera.open, isEmpty);
      });

      check('is let go before a result, also if the app just left', (t) async {
        await open(t, enrollment(samples: 1));
        await hold(t);
        final closing = camera.disposing = Completer();
        await background(t);
        await flash(t);
        await leave(t);
        expect(returned, isFalse);
        closing.complete();
        await leave(t);
        await leave(t);
        expect(returned, isTrue);
        await foreground(t);
        expect(camera.log, ['create 1', 'dispose 1']);
      });

      check('stays off when the app returns after a screen closed', (t) async {
        await open(t, detection(blink));
        nav(t).pop();
        await leave(t);
        await leave(t);
        await background(t);
        await foreground(t);
        expect(t.takeException(), isNull);
        expect(camera.log, ['create 1', 'dispose 1']);
      });

      check('denied for good is explained too', (t) async {
        camera.openError = CameraException(
          'CameraAccessDeniedWithoutPrompt',
          'raw',
        );
        await open(t, detection(blink));
        expect(find.textContaining('Allow it in the app settings'), findsOne);
      });
    });

    check('the face detector is not closed under a frame', (t) async {
      await open(t, detection(blink));
      final detecting = h.detecting = Completer();
      await h.frame(t, [face()]);
      nav(t).pop();
      await leave(t);
      await leave(t);
      expect(h.detectorCloses, 0);
      detecting.complete();
      await Harness.settle(t);
      expect(h.detectorCloses, 1);
    });

    group('liveness', () {
      final farAway = blink.copyWith(minFaceWidthFraction: 0.5);

      check('Retry shows no camera error that has passed', (t) async {
        await open(t, detection(blink.copyWith(livenessTimeoutSec: 0)));
        await h.frame(t, [face()]);
        await leave(t);
        await background(t);
        camera.openError = CameraException('busy', 'In use');
        await foreground(t);
        await background(t);
        camera.openError = null;
        await foreground(t);
        await t.tap(find.text('Retry'));
        await leave(t);
        expect(find.text('Blink your eyes'), findsOneWidget);
      });

      check('a later Retry does not repeat an old camera error', (t) async {
        await open(t, detection(blink.copyWith(livenessTimeoutSec: 0)));
        await h.frame(t, [face()]);
        await leave(t);
        camera.errors.add(const CameraErrorEvent(1, 'glitch'));
        await Harness.settle(t);
        await t.tap(find.text('Retry'));
        await leave(t);
        expect(find.textContaining('glitch'), findsOneWidget);
        await h.frame(t, [face()]);
        await leave(t);
        await t.tap(find.text('Retry'));
        await leave(t);
        expect(find.textContaining('glitch'), findsNothing);
      });

      check('survives a frame in which the face has no id', (t) async {
        await open(t, detection(blink));
        await show(t, [face(), face(eyes: 0.1, id: null), face()]);
        await leave(t);
        expect(returned, isTrue);
      });

      check('gives whoever comes next the full time', (t) async {
        await open(t, detection(farAway.copyWith(livenessTimeoutSec: 1)));
        await show(t, [
          for (final eyes in [0.9, 0.1, 0.9]) face(box: tiny, eyes: eyes),
        ]);
        expect(find.text('Move a bit closer'), findsOneWidget);
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1100)),
        );
        await h.frame(t, [face(id: 2)]);
        await leave(t);
        expect(find.text('Liveness Failed'), findsNothing);
        expect(find.text('Blink your eyes'), findsOneWidget);
      });

      check('one closed eye is not a blink', (t) async {
        for (final side in ['left', 'right']) {
          await open(t, detection(blink));
          final wink = face()..['${side}EyeOpenProbability'] = 0.1;
          await show(t, [face(), wink, face()]);
          await leave(t);
          expect(find.text('Blink your eyes'), findsOneWidget, reason: side);
          await t.pumpWidget(const SizedBox());
          await Harness.settle(t);
        }
      });

      for (final (name, config, before, after) in [
        ('eyes closed', blink, [face(), face(eyes: 0.1)], face(id: 2)),
        (
          'a neutral mouth',
          smile,
          List.filled(5, face()),
          face(id: 2, smile: 1),
        ),
        ('a straight head', turn, [face()], face(id: 2, yaw: 30)),
      ]) {
        check('$name on one face proves nothing for another', (t) async {
          await open(t, detection(config));
          await show(t, [...before, after]);
          await leave(t);
          expect(returned, isFalse);
        });
      }

      check('a face need not be perfectly neutral or straight first', (
        t,
      ) async {
        await open(t, detection(smile));
        await show(t, [
          for (var i = 0; i < 5; i++) face(smile: 0.17),
          face(smile: 0.8),
        ]);
        await leave(t);
        expect(returned, isTrue);
        returned = false;
        await open(t, detection(turn));
        await show(t, [face(yaw: 9), face(yaw: 25)]);
        await leave(t);
        expect(returned, isTrue);
      });

      // What ML Kit gave for unchanging and hand-held pictures of one smile.
      for (final (name, scores) in [
        (
          'still',
          [0.068, ...List.filled(10, 0.343), ...List.filled(12, 0.701)],
        ),
        ('tilted', [0.671, ...List.filled(10, 0.701), 0.343, 0.753]),
        ('small', [0.138, 0.47, 0.47, 0.701, 0.54, 0.54]),
        ('hand-held', [0.773, 0.778, 0.065, 0.753, 0.701, 0.391, 0.773]),
      ]) {
        check('a $name picture of a smile does not pass', (t) async {
          await open(t, detection(smile));
          for (var round = 0; round < 5; round++) {
            await show(t, [for (final s in scores) face(smile: s)]);
          }
          await leave(t);
          expect(returned, isFalse);
        });
      }

      check('says what to do first when already smiling or turned', (t) async {
        await open(t, detection(smile));
        expect(find.text('Please smile'), findsOneWidget);
        await h.frame(t, [face(smile: 1)]);
        expect(find.text('Relax your face, then smile'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
        await Harness.settle(t);
        await open(t, detection(turn));
        expect(find.text('Slowly turn your head'), findsOneWidget);
        await h.frame(t, [face(yaw: 30)]);
        expect(find.text('Look straight ahead'), findsOneWidget);
      });
    });

    check('leaving frees the anti-spoof model', (t) async {
      final model = CloseCountingSpoofModel();
      createSpoofDetector = (asset) =>
          SpoofDetector(modelAsset: asset)
            ..interpreterLoader = (_) async => model;
      await open(
        t,
        detection(
          noLiveness.copyWith(passiveSpoofEnabled: true),
          spoofModelAsset: 'spoof',
        ),
      );
      await h.frame(t, [face()]);
      await leave(t);
      await leave(t);
      expect(returned, isTrue);
      expect(model.closed, isTrue);
    });

    for (final (name, screen) in [
      ('a match', detection(noLiveness)),
      ('an enrollment', enrollment(samples: 1)),
    ]) {
      Future<Completer<void>> finishing(WidgetTester t) async {
        await open(t, screen);
        final closing = camera.disposing = Completer();
        await hold(t, frames: screen is DetectionScreen ? 1 : 5);
        await flash(t);
        return closing;
      }

      check('Back while $name lets the camera go closes one page', (t) async {
        final closing = await finishing(t);
        nav(t).pop();
        await t.pump();
        closing.complete();
        await Harness.settle(t);
        await leave(t);
        expect(t.takeException(), isNull);
        expect(find.text('home'), findsOneWidget);
        expect(result, isNull);
      });

      check('removing the app while $name lets the camera go', (t) async {
        final closing = await finishing(t);
        await t.pumpWidget(const SizedBox());
        closing.complete();
        await Harness.settle(t);
        expect(t.takeException(), isNull);
      });
    }

    check('enrollment captures nothing under a dialog', (t) async {
      await open(t, enrollment());
      unawaited(
        showDialog<void>(
          context: t.element(find.byType(Scaffold)),
          builder: (_) => const Text('host'),
        ),
      );
      await leave(t);
      await hold(t, frames: 6);
      nav(t).pop();
      await leave(t);
      expect(find.text('0/3  •  Look straight ahead'), findsOneWidget);
    });

    check('every pose has to be held, not only the first', (t) async {
      await open(t, enrollment());
      await hold(t);
      await flash(t);
      await hold(t, yaw: -20, frames: 4);
      await flash(t);
      expect(find.textContaining('1/3'), findsOneWidget);
      await hold(t, yaw: -20, frames: 1);
      await flash(t);
      expect(find.textContaining('2/3'), findsOneWidget);
    });
  });

  group('store', () {
    late Directory docs;
    late File file;

    setUp(() {
      docs = Directory.systemTemp.createTempSync('r3_gaps');
      file = File('${docs.path}/face_profiles.json');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => docs.path,
          );
    });
    tearDown(() {
      FaceProfileStore.resetPendingOperations();
      docs.deleteSync(recursive: true);
    });

    String photo(String path) =>
        (File('${docs.path}/$path')
              ..createSync(recursive: true)
              ..writeAsStringSync(path))
            .path;
    final pixel = img.Image(width: 2, height: 2);

    for (final (name, entry) in [
      ('a name that is no text', '{"id":"a","name":7,"photoPath":""}'),
      ('a photo path that is no text', '{"id":"a","name":"A","photoPath":7}'),
      ('an entry that is no profile', '"junk"'),
      ('an entry without an id', '{"name":"A","photoPath":""}'),
    ]) {
      test('$name is backed up before it is lost', () async {
        file.writeAsStringSync('[$entry]');
        await FaceProfileStore().add(person('b'));
        final backup = File('${file.path}.corrupt');
        expect(backup.existsSync(), isTrue);
        expect(backup.readAsStringSync(), '[$entry]');
      });
    }

    test('damaged files of different lengths are all backed up', () async {
      for (final content in ['[{"id":"a"', '[{"id":"a","name"']) {
        file.writeAsStringSync(content);
        await FaceProfileStore().add(person('b'));
      }
      expect(
        File('${file.path}.corrupt.1').readAsStringSync(),
        '[{"id":"a","name"',
      );
    });

    test('an overflowing number does not make the store read-only', () async {
      file.writeAsStringSync(
        '[{"id":"a","name":"A","photoPath":"","templates":[[1e999],[1]]}]',
      );
      final store = FaceProfileStore();
      await store.add(person('b'));
      expect(store.byId('a')!.templates, [
        [1.0],
      ]);
    });

    test('merging into somebody removed meanwhile keeps both angles', () async {
      final store = FaceProfileStore();
      final ann = person('ann', template: [1, 0]);
      await store.add(ann);
      await store.removeById('ann');
      await store.mergeInto(
        ann,
        newTemplates: [
          [0, 1],
        ],
      );
      expect(store.byId('ann')!.templates, [
        [1, 0],
        [0, 1],
      ]);
    });

    test('removing a person deletes a photo kept elsewhere', () async {
      final own = photo('album/ann.jpg');
      final store = FaceProfileStore();
      await store.add(person('ann', photo: own));
      await store.removeById('ann');
      expect(File(own).existsSync(), isFalse);
    });

    test("replacing a photo leaves the app's own file alone", () async {
      final own = photo('album/ann.jpg');
      final store = FaceProfileStore();
      await store.add(person('ann', photo: own));
      await store.update(person('ann', photo: photo('faces/ann.jpg')));
      expect(File(own).existsSync(), isTrue);
    });

    test('a photo saved by savePhoto is deleted with its person', () async {
      final store = FaceProfileStore();
      final path = await FaceProfileStore.savePhoto(pixel, 'ann');
      await store.add(person('ann', photo: path));
      await store.removeById('ann');
      expect(File(path).existsSync(), isFalse);
    });

    test('a photo saved while an older change waits is kept', () async {
      final store = FaceProfileStore();
      final path = await FaceProfileStore.savePhoto(pixel, 'ann');
      await store.add(person('ann', photo: path));
      final removal = store.removeById('ann');
      await FaceProfileStore.savePhoto(pixel, 'ann');
      await store.add(person('ann', photo: path));
      await removal;
      expect(File(path).existsSync(), isTrue);
    });

    test('a file somebody else has open briefly is still replaced', () async {
      final store = FaceProfileStore();
      await store.add(person('a'));
      final handle = file.openSync(); // Windows: cannot be renamed over.
      final closing = Future<void>.delayed(
        const Duration(milliseconds: 50),
        handle.closeSync,
      );
      await store.add(person('b'));
      await closing;
      expect(jsonDecode(file.readAsStringSync()), hasLength(2));
    }, skip: !Platform.isWindows);

    group('clear', () {
      test('leaves files that only look like its copies', () async {
        final notes = File('${file.path}.corrupt.txt')..writeAsStringSync('x');
        await FaceProfileStore().clear();
        expect(notes.existsSync(), isTrue);
      });

      test('erases the other copies when one cannot be', () async {
        final locked = File('${file.path}.corrupt')..writeAsStringSync('1');
        final other = File('${file.path}.corrupt.1')..writeAsStringSync('2');
        final handle = locked.openSync(); // Windows: cannot be deleted.
        try {
          await expectLater(
            FaceProfileStore().clear(),
            throwsA(isA<FileSystemException>()),
          );
        } finally {
          handle.closeSync();
        }
        expect(other.existsSync(), isFalse);
      }, skip: !Platform.isWindows);

      test('erases photos named by a damaged file from an old iOS '
          'container', () async {
        final path = photo('faces/a.jpg');
        file.writeAsStringSync('[{"photoPath":"/old/Documents/faces/a.jpg",');
        await FaceProfileStore().clear();
        expect(File(path).existsSync(), isFalse);
      });

      test('erases photos named by a file with garbled bytes', () async {
        final path = photo('faces/a.jpg');
        file.writeAsBytesSync([
          ...utf8.encode('[{"name":"'),
          0xff,
          ...utf8.encode('","photoPath":${jsonEncode(path)}}]'),
        ]);
        await FaceProfileStore().clear();
        expect(File(path).existsSync(), isFalse);
      });

      test('works when a damaged file names an unreadable path', () async {
        file.writeAsStringSync(r'[{"photoPath":"\q"},');
        final store = FaceProfileStore();
        await store.clear();
        expect(file.readAsStringSync(), '[]');
      });

      test('erases photos after an unreadable path', () async {
        final path = photo('faces/a.jpg');
        // Zeroed blocks, as a power cut leaves them.
        file.writeAsStringSync(
          '[{"photoPath":"/x/\x00\x00\x00"},{"photoPath":${jsonEncode(path)}},',
        );
        await FaceProfileStore().clear();
        expect(File(path).existsSync(), isFalse);
      });
    });

    test('profiles that differ only in photo or template are not equal', () {
      final ann = person('ann', template: [1, 0]);
      expect(ann, person('ann', template: [1, 0]));
      expect(ann, isNot(person('ann', template: [0, 1])));
      expect(ann, isNot(person('ann', photo: 'new.jpg', template: [1, 0])));
      final both = ann.copyWith(
        templates: [
          [1, 0],
          [0, 1],
        ],
      );
      expect(both, isNot(ann));
      expect(ann, isNot(both));
    });

    test('somebody else is not a duplicate', () async {
      final store = FaceProfileStore();
      await store.add(person('ann', template: [1, 0]));
      final probe = [
        [0.6, 0.8],
      ];
      expect(store.findDuplicate(probe, 0.61), isNull);
      expect(store.findDuplicate(probe, 0.59)?.id, 'ann');
    });

    test('one unreadable template of several is backed up', () async {
      const content = '[{"id":"a","name":"A","templates":[[1,0],"x"]}]';
      file.writeAsStringSync(content);
      final store = FaceProfileStore();
      await store.add(person('b'));
      expect(File('${file.path}.corrupt').readAsStringSync(), content);
      expect(store.byId('a')!.templates, [
        [1.0, 0.0],
      ]);
    });

    test('a saved configuration keeps the limits of its values', () {
      final low = RecognitionConfig.fromJson({'matchThreshold': -0.5});
      expect(low.matchThreshold, -0.5);
      const d = RecognitionConfig();
      final none = RecognitionConfig.fromJson({'enrollSamples': 0});
      expect(none.enrollSamples, d.enrollSamples);
    });
  });
}
