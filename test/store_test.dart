import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory docs;
  late File file;

  void useDocuments(String path) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => path,
        );
  }

  setUp(() {
    docs = Directory.systemTemp.createTempSync('face_store_test');
    file = File('${docs.path}/face_profiles.json');
    useDocuments(docs.path);
  });

  tearDown(() => docs.deleteSync(recursive: true));

  FaceProfile person(
    String id, {
    String photoPath = '',
    List<List<double>> templates = const [
      [1, 0],
    ],
  }) => FaceProfile(
    id: id,
    name: 'Name $id',
    photoPath: photoPath,
    templates: templates,
  );

  void writeFile(List<Object?> entries) =>
      file.writeAsStringSync(jsonEncode(entries));

  List<String> idsOnDisk() => [
    for (final e in jsonDecode(file.readAsStringSync()) as List)
      (e as Map)['id'] as String,
  ];

  List<String> ids(FaceProfileStore store) =>
      store.all.map((p) => p.id).toList();

  List<String> filesIn(Directory dir) =>
      dir.listSync().map((e) => e.path.split(RegExp(r'[/\\]')).last).toList()
        ..sort();

  String touchPhoto(String name) {
    final photo = File('${docs.path}/faces/$name');
    photo.parent.createSync();
    photo.writeAsStringSync('jpeg');
    return photo.path;
  }

  test('loads a file written by 1.1.0', () async {
    file.writeAsStringSync(
      '[{"id":"a","name":"Ann","photoPath":"/gone/a.jpg",'
      '"templates":[[0.1,-0.2],[1.0,0.0]]},'
      '{"id":"b","name":"Bob","photoPath":"","templates":[]}]',
    );
    final store = FaceProfileStore();
    await store.load();
    expect(ids(store), ['a', 'b']);
    expect(store.byId('a')!.photoPath, '/gone/a.jpg');
    expect(store.byId('a')!.templates, [
      [0.1, -0.2],
      [1.0, 0.0],
    ]);
    await store.add(person('c'));
    expect(filesIn(docs), ['face_profiles.json']);
  });

  group('changes before load() keep what is saved:', () {
    final changes = <String, (Future<void> Function(FaceProfileStore), List)>{
      'add': ((s) => s.add(person('c')), ['a', 'b', 'c']),
      'update': ((s) => s.update(person('c')), ['a', 'b', 'c']),
      'mergeInto': (
        (s) => s.mergeInto(person('a'), newTemplates: []),
        ['a', 'b'],
      ),
      'removeById': ((s) => s.removeById('a'), ['b']),
    };
    changes.forEach((name, change) {
      test(name, () async {
        writeFile([person('a').toJson(), person('b').toJson()]);
        final store = FaceProfileStore();
        await change.$1(store);
        expect(idsOnDisk(), change.$2);
        expect(ids(store), change.$2);
        expect(store.isLoaded, isTrue);
      });
    });
  });

  group('damaged files', () {
    test('malformed entries are skipped and the original is kept', () async {
      writeFile([
        person('a').toJson(),
        'junk',
        {'name': 'no id'},
        {
          'id': 'b',
          'templates': [
            [1, 0],
            ['x'],
          ],
        },
      ]);
      final original = file.readAsStringSync();
      final store = FaceProfileStore();
      await store.load();
      expect(ids(store), ['a', 'b']);
      expect(store.byId('b')!.templates, hasLength(1));

      await store.add(person('c'));
      expect(idsOnDisk(), ['a', 'b', 'c']);
      expect(File('${file.path}.corrupt').readAsStringSync(), original);
      await store.add(person('d'));
      expect(filesIn(docs), [
        'face_profiles.json',
        'face_profiles.json.corrupt',
      ]);
    });

    test('unreadable files are copied aside before being replaced', () async {
      final contents = ['[{"id":"a"', '{"id":"a"}', '[{"id":"b"'];
      for (final content in [...contents, contents.first]) {
        file.writeAsStringSync(content);
        final store = FaceProfileStore();
        await store.load();
        expect(store.all, isEmpty);
        expect(file.readAsStringSync(), content);
        await store.add(person('new'));
        expect(idsOnDisk(), ['new']);
      }
      expect([
        for (final suffix in ['', '.1', '.2'])
          File('${file.path}.corrupt$suffix').readAsStringSync(),
      ], contents);
      expect(File('${file.path}.corrupt.3').existsSync(), isFalse);
    });

    test('clear also erases the copies of damaged files', () async {
      for (final content in ['[{"id":"a"', '[{"id":"b"']) {
        file.writeAsStringSync(content);
        await FaceProfileStore().add(person('new'));
      }
      file.writeAsStringSync('[{"id":"c"');
      expect(filesIn(docs), hasLength(3));
      await FaceProfileStore().clear();
      expect(filesIn(docs), ['face_profiles.json']);
      expect(idsOnDisk(), isEmpty);
    });

    test('invalid UTF-8 counts as damage, not as a read error', () async {
      file.writeAsBytesSync([0x5b, 0xff, 0xfe]);
      final store = FaceProfileStore();
      await store.load();
      await store.add(person('new'));
      expect(File('${file.path}.corrupt').readAsBytesSync(), [
        0x5b,
        0xff,
        0xfe,
      ]);
    });

    test('an empty file is simply empty', () async {
      file.writeAsStringSync(' \n');
      final store = FaceProfileStore();
      await store.add(person('new'));
      expect(filesIn(docs), ['face_profiles.json']);
    });
  });

  test('a failed read surfaces and is never followed by a write', () async {
    writeFile([person('a').toJson()]);
    final original = file.readAsStringSync();
    final store = FaceProfileStore();
    await IOOverrides.runZoned(
      () async {
        await expectLater(store.load(), throwsA(isA<FileSystemException>()));
        expect(store.isLoaded, isFalse);
        await expectLater(
          store.add(person('b')),
          throwsA(isA<FileSystemException>()),
        );
      },
      createFile: (path) => _UnreadableFile(
        // The parent zone's real file.
        Zone.root.run(() => File(path)),
      ),
    );
    expect(file.readAsStringSync(), original);
    await store.load();
    expect(ids(store), ['a']);
  });

  group('writing', () {
    test('concurrent changes all survive, in order', () async {
      final store = FaceProfileStore();
      await Future.wait([
        store.load(),
        for (int i = 0; i < 20; i++) store.add(person('$i')),
        store.removeById('3'),
      ]);
      final expected = [
        for (int i = 0; i < 20; i++)
          if (i != 3) '$i',
      ];
      expect(ids(store), expected);
      expect(idsOnDisk(), expected);
      expect(filesIn(docs), ['face_profiles.json']);
    });

    test('two stores on one file do not lose each other\'s changes', () async {
      final one = FaceProfileStore(), two = FaceProfileStore();
      await one.load();
      await two.load();
      await Future.wait([
        for (int i = 0; i < 5; i++) ...[
          one.add(person('one$i')),
          two.add(person('two$i')),
        ],
      ]);
      expect(idsOnDisk(), hasLength(10));
      await one.load();
      expect(one.count, 10);
    });

    test('a failed write is reported, changes nothing and does not block '
        'later ones', () async {
      final photo = touchPhoto('a.jpg');
      final store = FaceProfileStore();
      await store.add(person('a', photoPath: photo));
      final original = file.readAsStringSync();

      // A directory in the way of both the file and its temporary copy.
      file.renameSync('${docs.path}/saved');
      final obstacle = Directory('${file.path}/x')..createSync(recursive: true);
      final failed = expectLater(
        store.add(person('b')),
        throwsA(isA<FileSystemException>()),
      );
      final removal = expectLater(
        store.removeById('a'),
        throwsA(isA<FileSystemException>()),
      );
      await failed;
      await removal;
      expect(ids(store), ['a']);
      expect(File(photo).existsSync(), isTrue);

      obstacle.parent.deleteSync(recursive: true);
      File('${docs.path}/saved').renameSync(file.path);
      expect(file.readAsStringSync(), original);
      await store.add(person('c'));
      expect(idsOnDisk(), ['a', 'c']);
    });

    test(
      'non-finite templates are refused without harming the store',
      () async {
        final store = FaceProfileStore();
        await store.add(person('a'));
        final bad = person(
          'b',
          templates: [
            [double.nan],
          ],
        );
        await expectLater(store.add(bad), throwsArgumentError);
        await expectLater(store.update(bad), throwsArgumentError);
        await expectLater(
          store.mergeInto(
            person('a'),
            newTemplates: [
              [double.infinity],
            ],
          ),
          throwsArgumentError,
        );
        expect(ids(store), ['a']);
        await store.add(person('c'));
        expect(idsOnDisk(), ['a', 'c']);
      },
    );
  });

  group('stored templates', () {
    test('are not affected by changes to the lists passed in', () async {
      final template = <double>[1, 0];
      final templates = [template];
      final store = FaceProfileStore();
      final adding = store.add(person('a', templates: templates));
      template[0] = double.nan;
      templates.clear();
      await adding;
      expect(store.byId('a')!.templates, [
        [1, 0],
      ]);
      expect(() => store.all.first.templates.clear(), throwsUnsupportedError);
      expect(
        () => store.all.first.templates.first[0] = 2,
        throwsUnsupportedError,
      );
    });

    test('all is a snapshot', () async {
      final store = FaceProfileStore();
      await store.add(person('a'));
      final before = store.all;
      await store.add(person('b'));
      expect(before, hasLength(1));
      expect(() => before.clear(), throwsUnsupportedError);
    });

    test('merges from the same outdated profile add up, to the cap', () async {
      final store = FaceProfileStore();
      final stale = person('a');
      await store.add(stale);
      await Future.wait([
        for (int i = 1; i <= 3; i++)
          store.mergeInto(
            stale,
            newTemplates: [
              [0, i.toDouble()],
            ],
          ),
      ]);
      expect(store.byId('a')!.templates, [
        [1, 0],
        [0, 1],
        [0, 2],
        [0, 3],
      ]);
      final merged = await store.mergeInto(
        stale,
        newTemplates: [
          for (int i = 0; i < 10; i++) [9, i.toDouble()],
        ],
        photoPath: 'p.jpg',
      );
      expect(merged.templates, hasLength(12));
      expect(merged.templates.first, [0, 2]);
      expect(merged.photoPath, 'p.jpg');
    });
  });

  test('findDuplicate ignores incomparable templates', () async {
    final store = FaceProfileStore();
    await store.add(
      person(
        'bad',
        templates: [
          [],
          [0, 0],
          [1, 0, 0],
        ],
      ),
    );
    const probes = <List<double>>[
      [double.nan, 0],
      [],
      [1, 0],
    ];
    expect(store.findDuplicate(probes, -2), isNull);
    await store.add(person('good'));
    expect(store.findDuplicate(probes, 0.9)!.id, 'good');
  });

  group('photos', () {
    test('a path from an old iOS container is resolved on load', () async {
      final current = touchPhoto('a.jpg');
      writeFile([
        person('a', photoPath: '/old/Documents/faces/a.jpg').toJson(),
        person('b', photoPath: '/old/Documents/faces/b.jpg').toJson(),
        person('c', photoPath: '/elsewhere/a.jpg').toJson(),
      ]);
      final store = FaceProfileStore();
      await store.load();
      expect(
        File(store.byId('a')!.photoPath).absolute.path,
        File(current).absolute.path,
      );
      // Not there either, and not saved by savePhoto: left alone.
      expect(store.byId('b')!.photoPath, '/old/Documents/faces/b.jpg');
      expect(store.byId('c')!.photoPath, '/elsewhere/a.jpg');
    });

    test('removal deletes the photo even when its path is stale', () async {
      final a = touchPhoto('a.jpg'), b = touchPhoto('b.jpg');
      writeFile([
        person('a', photoPath: '/old/Documents/faces/a.jpg').toJson(),
        person('b', photoPath: '/old/Documents/faces/b.jpg').toJson(),
      ]);
      final store = FaceProfileStore();
      await store.load();
      await store.removeById('a');
      expect(File(a).existsSync(), isFalse);
      expect(File(b).existsSync(), isTrue);
      await store.clear();
      expect(File(b).existsSync(), isFalse);
      expect(idsOnDisk(), isEmpty);
    });

    test('removal keeps a photo somebody else still uses', () async {
      final shared = touchPhoto('shared.jpg');
      final store = FaceProfileStore();
      await store.add(person('a', photoPath: shared));
      await store.add(person('b', photoPath: shared));
      await store.removeById('a');
      expect(File(shared).existsSync(), isTrue);
      await store.removeById('b');
      expect(File(shared).existsSync(), isFalse);
    });

    test('savePhoto stays in the faces folder whatever the id', () async {
      final image = img.Image(width: 4, height: 4);
      final faces = Directory('${docs.path}/faces');
      final paths = [
        for (final id in ['alice', '../up', r'..\up', '..', 'a/b', 'a_b'])
          await FaceProfileStore.savePhoto(image, id),
      ];
      expect(paths.first, '${docs.path}/faces/alice.jpg');
      expect(paths.toSet(), hasLength(6));
      expect(filesIn(docs), ['faces']);
      expect(faces.listSync().whereType<File>(), hasLength(6));
      for (final path in paths) {
        expect(File(path).existsSync(), isTrue);
      }
    });
  });
}

/// Exists, but cannot be read, like a file that is locked or still encrypted.
class _UnreadableFile implements File {
  _UnreadableFile(this._real);
  final File _real;

  Never _fail() => throw FileSystemException('Cannot read', path);

  @override
  String get path => _real.path;
  @override
  File get absolute => _real.absolute;
  @override
  Directory get parent => _real.parent;
  @override
  Future<bool> exists() => _real.exists();
  @override
  bool existsSync() => _real.existsSync();
  @override
  Future<Uint8List> readAsBytes() async => _fail();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) async => _fail();
  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => _real.writeAsString(
    contents,
    mode: mode,
    encoding: encoding,
    flush: flush,
  );
  @override
  Future<File> rename(String newPath) => _real.rename(newPath);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
