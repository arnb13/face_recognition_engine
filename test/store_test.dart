import 'dart:convert';
import 'dart:io';

import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

FaceProfile person(String id, {String photoPath = '', double value = 1}) =>
    FaceProfile(
      id: id,
      name: id,
      photoPath: photoPath,
      templates: [
        [value, 0],
      ],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory docs;
  late File file;

  setUp(() {
    docs = Directory.systemTemp.createTempSync('store_test');
    file = File('${docs.path}/face_profiles.json');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => docs.path,
        );
  });
  tearDown(() => docs.deleteSync(recursive: true));

  void save(List<Object?> entries) =>
      file.writeAsStringSync(jsonEncode(entries));
  List<Object?> saved() => [
    for (final e in jsonDecode(file.readAsStringSync()) as List)
      (e as Map)['id'],
  ];
  List<String> ids(FaceProfileStore store) => [for (final p in store.all) p.id];
  List<String> copies() => [
    for (final f in docs.listSync().whereType<File>())
      if (f.path.contains('.corrupt')) f.readAsStringSync(),
  ]..sort();

  group('changes before load', () {
    test('keep the people already saved', () async {
      save([person('a'), person('b')]);
      final store = FaceProfileStore();
      final adding = store.add(person('c'));
      expect(ids(store), ['c'], reason: 'visible at once');
      await adding;
      expect(saved(), ['a', 'b', 'c']);
      expect(ids(store), ['a', 'b', 'c']);
      expect(store.isLoaded, isFalse);
    });

    test('reach the people already saved', () async {
      final photo = File('${docs.path}/a.jpg')..writeAsStringSync('x');
      save([person('a', photoPath: photo.path), person('b')]);
      await FaceProfileStore().removeById('a');
      expect(saved(), ['b']);
      expect(photo.existsSync(), isFalse);

      await FaceProfileStore().update(person('b', value: 2));
      final store = FaceProfileStore();
      await store.load();
      expect(store.byId('b')!.templates, [
        [2.0, 0.0],
      ]);

      await FaceProfileStore().clear();
      expect(saved(), isEmpty);
    });

    test('survive a load that overlaps them', () async {
      save([person('a')]);
      final store = FaceProfileStore();
      final loading = store.load();
      final adding = store.add(person('b'));
      await loading;
      expect(ids(store), ['a', 'b']);
      await adding;
      expect(saved(), ['a', 'b']);
    });
  });

  test('changes show at once and overlapping ones are all saved', () async {
    final store = FaceProfileStore();
    await store.load();
    final writes = [for (var i = 0; i < 20; i++) store.add(person('$i'))];
    expect(store.count, 20);
    await Future.wait(writes);
    expect(saved(), hasLength(20));
  });

  test('load again shows what the file holds now', () async {
    final store = FaceProfileStore();
    await store.add(person('a'));
    save([person('b')]);
    await store.load();
    expect(ids(store), ['b']);
  });

  group('a damaged file', () {
    for (final (name, bytes) in [
      ('truncated', utf8.encode('[{"id":"a"')),
      ('not a list', utf8.encode('{"id":"a"}')),
      ('not text', [0xff, 0xfe, 0x41]),
    ]) {
      test('that is $name counts as empty and is copied first', () async {
        file.writeAsBytesSync(bytes);
        final store = FaceProfileStore();
        await store.load();
        expect(store.isLoaded, isTrue);
        expect(store.all, isEmpty);
        expect(docs.listSync(), hasLength(1), reason: 'loading writes nothing');
        await store.add(person('b'));
        await store.add(person('c'));
        expect(saved(), ['b', 'c']);
        expect(docs.listSync(), hasLength(2));
        expect(File('${file.path}.corrupt').readAsBytesSync(), bytes);
      });
    }

    test('is copied without load too, never over an earlier copy', () async {
      for (final content in ['[1', '[2']) {
        file.writeAsStringSync(content);
        await FaceProfileStore().add(person('b'));
      }
      expect(copies(), ['[1', '[2']);
    });

    test('keeps its readable people', () async {
      save([person('a'), 'junk', person('b')]);
      final before = file.readAsStringSync();
      final store = FaceProfileStore();
      await store.load();
      expect(ids(store), ['a', 'b']);
      await store.add(person('c'));
      expect(saved(), ['a', 'b', 'c']);
      expect(copies(), [before]);
    });

    test('leaves no copy behind after clear', () async {
      file.writeAsStringSync('[1');
      await FaceProfileStore().add(person('a'));
      file.writeAsStringSync('[2');
      final store = FaceProfileStore();
      await store.load();
      await store.clear();
      expect(copies(), isEmpty);
      expect(saved(), isEmpty);
    });
  });

  test('a file that cannot be read is not replaced', () async {
    final store = FaceProfileStore();
    var reachable = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async =>
              reachable ? docs.path : throw PlatformException(code: 'busy'),
        );
    save([person('a')]);
    await store.load();
    expect(store.all, isEmpty);
    await expectLater(store.add(person('b')), throwsA(isA<Exception>()));
    expect(ids(store), ['b']);
    reachable = true;
    await store.add(person('c'));
    expect(ids(store), ['a', 'b', 'c']);
  });

  test('photos stay inside faces/, other names are unchanged', () async {
    final image = img.Image(width: 4, height: 4);
    for (final (id, name) in [
      ('ann', 'ann.jpg'),
      ('50% a', '50% a.jpg'),
      ('../up', '..%2Fup.jpg'),
      (r'..\up', '..%5Cup.jpg'),
      ('/etc/x', '%2Fetc%2Fx.jpg'),
      ('..', '...jpg'),
    ]) {
      final path = await FaceProfileStore.savePhoto(image, id);
      expect(path, '${docs.path}/faces/$name');
      expect(File(path).existsSync(), isTrue);
    }
    expect(docs.listSync(), hasLength(1));
  });
}
