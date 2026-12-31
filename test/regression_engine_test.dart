// Regressions found while attacking the 2.0.0 rewrite.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_litert/flutter_litert.dart' show Interpreter;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

class _OneScore implements Interpreter {
  @override
  void run(Object input, Object output) => (output as List)[0] = <double>[0.1];
  @override
  void close() {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory docs;
  late File file;

  void useDocuments(String path) => TestDefaultBinaryMessengerBinding
      .instance
      .defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async => path,
      );

  setUp(() {
    docs = Directory.systemTemp.createTempSync('r2_engine');
    file = File('${docs.path}/face_profiles.json');
    useDocuments(docs.path);
  });
  tearDown(() {
    FaceProfileStore.resetPendingOperations();
    try {
      docs.deleteSync(recursive: true);
    } catch (_) {}
  });

  FaceProfile person(String id, {String photo = ''}) => FaceProfile(
    id: id,
    name: id,
    photoPath: photo,
    templates: const [
      [1, 0],
    ],
  );
  String photo(String name) =>
      (File('${docs.path}/faces/$name')
            ..createSync(recursive: true)
            ..writeAsStringSync(name))
          .path;
  final pixel = img.Image(width: 2, height: 2);

  test('clear: photos are erased even if a .corrupt copy cannot be', () async {
    final a = photo('a.jpg');
    file.writeAsStringSync(jsonEncode([person('a', photo: a).toJson()]));
    final locked = File('${file.path}.corrupt')..writeAsStringSync('old');
    final handle = locked.openSync(); // Windows: open files are undeletable.
    final store = FaceProfileStore();
    await store.load();
    try {
      await store.clear();
    } on FileSystemException catch (_) {}
    handle.closeSync();
    await store.clear();
    expect(locked.existsSync(), isFalse);
    expect(File(a).existsSync(), isFalse);
  }, skip: !Platform.isWindows);

  test(
    'clear: erases .corrupt copies even after a gap in the numbering',
    () async {
      final later = File('${file.path}.corrupt.1')..writeAsStringSync('faces');
      await FaceProfileStore().clear();
      expect(later.existsSync(), isFalse);
    },
  );

  test('clear erases photos that only damaged files still name', () async {
    final a = photo('a.jpg'), b = photo('b.jpg');
    final outside = File('${docs.path}/other.db')..writeAsStringSync('x');
    file.writeAsStringSync('[{"photoPath":${jsonEncode(a)},"id"');
    await FaceProfileStore().add(person('new'));
    file.writeAsStringSync(
      '[{"photoPath":${jsonEncode(b)}},'
      '{"photoPath":${jsonEncode(outside.path)},',
    );
    await FaceProfileStore().clear();
    expect(File(a).existsSync(), isFalse);
    expect(File(b).existsSync(), isFalse);
    expect(outside.existsSync(), isTrue);
  });

  test('mergeInto from an outdated profile keeps the newer photo', () async {
    final p1 = photo('1.jpg'), p2 = photo('2.jpg');
    final store = FaceProfileStore();
    final stale = person('a', photo: p1);
    await store.add(stale);
    await store.update(person('a', photo: p2));
    await store.mergeInto(stale, newTemplates: []);
    expect(store.byId('a')!.photoPath, p2);
  });

  test('a replaced photo does not outlive the person', () async {
    final p1 = photo('1.jpg'), p2 = photo('2.jpg');
    final store = FaceProfileStore();
    await store.add(person('a', photo: p1));
    await store.mergeInto(store.byId('a')!, newTemplates: [], photoPath: p2);
    await store.removeById('a');
    expect(File(p2).existsSync(), isFalse);
    expect(File(p1).existsSync(), isFalse);
  });

  test('savePhoto: "a/b" and "a%2Fb" do not share a file', () async {
    final a = await FaceProfileStore.savePhoto(pixel, 'a/b');
    final b = await FaceProfileStore.savePhoto(pixel, 'a%2Fb');
    expect(a, isNot(b));
  });

  testWidgets('load completes in a widget test when nothing is saved', (
    tester,
  ) async {
    final store = FaceProfileStore();
    unawaited(store.load());
    await tester.pump(const Duration(seconds: 1));
    expect(store.isLoaded, isTrue);
  });

  group('a store left busy by a widget test', () {
    late Directory shared;
    setUpAll(() => shared = Directory.systemTemp.createTempSync('r2_shared'));
    tearDownAll(() {
      try {
        shared.deleteSync(recursive: true);
      } catch (_) {}
    });
    setUp(() => useDocuments(shared.path));
    testWidgets('(leaves one)', (tester) async {
      unawaited(FaceProfileStore().add(person('a')));
      await tester.pump();
    });
    test('does not hang new stores on the same file', () async {
      final store = FaceProfileStore();
      await store.load().timeout(const Duration(seconds: 3));
    });
  });

  test('a change shows in memory once it is saved, not before', () async {
    final store = FaceProfileStore();
    await store.load();
    final adding = store.add(person('a'));
    final seen = store.count;
    await adding;
    expect(seen, 0);
    expect(store.count, 1);
  });

  test('a profile still equals itself after an unrelated change', () async {
    final store = FaceProfileStore();
    await store.add(person('a'));
    final selected = store.byId('a')!;
    await store.add(person('b'));
    expect(store.all.contains(selected), isTrue);
  });

  test(
    'removeById then re-enrolling the same id keeps the new photo',
    () async {
      final store = FaceProfileStore();
      await store.add(
        person('a', photo: await FaceProfileStore.savePhoto(pixel, 'a')),
      );
      final removal = store.removeById('a');
      final path = await FaceProfileStore.savePhoto(pixel, 'a');
      await store.add(person('a', photo: path));
      await removal;
      expect(File(path).existsSync(), isTrue);
    },
  );

  test('load reports a missing documents directory, then recovers', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => throw PlatformException(code: 'none'),
        );
    final store = FaceProfileStore();
    await expectLater(store.load(), throwsA(isA<PlatformException>()));
    expect(store.isLoaded, isFalse);
    useDocuments(docs.path);
    await store.load();
    expect(store.isLoaded, isTrue);
  });

  test('thresholds that accept nobody survive a round trip', () {
    final json = const RecognitionConfig(
      matchThreshold: 1.01,
      spoofLiveThreshold: 2,
    ).toJson();
    final config = RecognitionConfig.fromJson(json);
    expect(config.matchThreshold, 1.01);
    expect(config.spoofLiveThreshold, 2);
  });

  test(
    'a one-output spoof model keeps working with the default liveIndex',
    () async {
      final detector = SpoofDetector(
        modelAsset: 'x',
        numClasses: 1,
        applySoftmax: false,
      )..interpreterLoader = (_) async => _OneScore();
      await detector.load();
      expect(
        detector.liveProbability(
          img.Image(width: 9, height: 9),
          const Rect.fromLTWH(1, 1, 5, 5),
        ),
        0.1,
      );
    },
  );

  test(
    'removing "Bob" keeps the photo of "bob" (case-insensitive disk)',
    () async {
      final store = FaceProfileStore();
      for (final id in ['Bob', 'bob']) {
        await store.add(
          person(id, photo: await FaceProfileStore.savePhoto(pixel, id)),
        );
      }
      await store.removeById('Bob');
      expect(File(store.byId('bob')!.photoPath).existsSync(), isTrue);
    },
  );
}
