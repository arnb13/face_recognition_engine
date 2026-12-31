import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import 'face_profile.dart';
import 'face_recognition_util.dart';

/// Persistent store of enrolled [FaceProfile]s.
///
/// Profiles are kept in memory and written to a single JSON file in the app
/// documents directory; face photos are written as JPEGs alongside and
/// referenced by absolute path. Call [load] once before reading.
///
/// Every change re-reads the file, writes a new one and only then updates the
/// in-memory profiles, so a change that fails (its future completes with the
/// error) alters neither. Changes run one at a time, across all stores in the
/// isolate that use the same file.
///
/// A file that is damaged, wholly or in part, is copied to `<fileName>.corrupt`
/// (then `.corrupt.1`, …) before it is first replaced. These copies may hold
/// face embeddings, also of people removed since. Only [clear] deletes them.
///
/// This is intentionally instance-based (rather than the static singleton the
/// original app used) so apps can keep separate stores, test against temp
/// directories, and avoid global state.
class FaceProfileStore {
  /// Upper bound on stored templates per person, so repeated re-enrollment
  /// doesn't grow a profile without limit. Oldest templates are dropped first.
  static const int maxTemplatesPerProfile = 12;

  /// The last queued operation on each store file, by absolute path.
  static final Map<String, Future<void>> _fileQueues = {};

  /// Name of the JSON file under the app documents directory.
  final String fileName;

  List<FaceProfile> _cache = const <FaceProfile>[];
  bool _loaded = false;

  /// The last operation queued on this instance; never completes with an error.
  Future<void> _queue = Future<void>.value();

  /// Creates a store backed by [fileName]. Nothing is read until [load].
  FaceProfileStore({this.fileName = 'face_profiles.json'});

  static Future<File> _fileInDocuments(String name) async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/$name');
  }

  /// Runs [action] on the store file once all earlier operations have ended,
  /// whether or not they succeeded.
  Future<T> _enqueue<T>(Future<T> Function(File file) action) {
    final result = _queue.then((_) async {
      final file = await _fileInDocuments(fileName);
      final key = file.absolute.path;
      final turn = (_fileQueues[key] ?? Future<void>.value()).then(
        (_) => action(file),
      );
      final done = turn.then<void>((_) {}, onError: (_) {});
      _fileQueues[key] = done;
      try {
        return await turn;
      } finally {
        if (identical(_fileQueues[key], done)) _fileQueues.remove(key);
      }
    });
    _queue = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  /// Loads persisted profiles into memory. Safe to call more than once.
  ///
  /// Damaged entries are skipped, and a wholly unreadable file counts as empty.
  /// If the file exists but reading it fails, the error is thrown and the
  /// profiles in memory stay as they were; calling this again retries.
  Future<void> load() => _enqueue((file) async {
    _cache = (await _read(file)).profiles;
    _loaded = true;
  });

  /// Reads [file]. `damaged` tells whether it holds anything that `profiles`
  /// does not represent, and so must be backed up before it is replaced.
  static Future<({List<FaceProfile> profiles, bool damaged})> _read(
    File file,
  ) async {
    final Uint8List bytes;
    if (await file.exists()) {
      bytes = await file.readAsBytes();
    } else {
      bytes = Uint8List(0);
    }

    final Object? decoded;
    try {
      final raw = utf8.decode(bytes);
      if (raw.trim().isEmpty) {
        return (profiles: <FaceProfile>[], damaged: false);
      }
      decoded = jsonDecode(raw);
    } on FormatException {
      return (profiles: <FaceProfile>[], damaged: true);
    }
    if (decoded is! List) return (profiles: <FaceProfile>[], damaged: true);

    final facesDir = (await _fileInDocuments('faces')).path;
    final profiles = <FaceProfile>[];
    bool damaged = false;
    for (final entry in decoded) {
      try {
        final profile = FaceProfile.fromJson(entry as Map<String, dynamic>);
        final templates = entry['templates'];
        if (entry['name'] is! String? ||
            entry['photoPath'] is! String? ||
            templates != null &&
                (templates is! List ||
                    templates.length != profile.templates.length)) {
          damaged = true;
        }
        profiles.add(
          _frozen(
            profile.copyWith(
              photoPath: await _currentPhotoPath(profile.photoPath, facesDir),
            ),
          ),
        );
      } on FormatException {
        damaged = true;
      } on TypeError {
        damaged = true;
      }
    }
    return (profiles: profiles, damaged: damaged);
  }

  /// Where a photo saved by [savePhoto] is now: iOS moves the documents
  /// directory when the app is updated, which leaves stored paths stale.
  static Future<String> _currentPhotoPath(String path, String facesDir) async {
    final segments = path.split(RegExp(r'[/\\]'));
    // Only a `faces/` photo is looked up by name; elsewhere the same file name
    // could belong to somebody else.
    if (segments.length < 2 || segments[segments.length - 2] != 'faces') {
      return path;
    }
    if (await File(path).exists()) return path;
    final moved = '$facesDir/${segments.last}';
    return await File(moved).exists() ? moved : path;
  }

  /// A deep, unmodifiable copy, so callers cannot alter stored templates.
  static FaceProfile _frozen(FaceProfile profile) => profile.copyWith(
    templates: List.unmodifiable(
      profile.templates.map(List<double>.unmodifiable),
    ),
  );

  /// [_frozen], but throws [ArgumentError] for numbers JSON cannot represent.
  static FaceProfile _validated(FaceProfile profile) {
    if (profile.templates.any((t) => t.any((n) => !n.isFinite))) {
      throw ArgumentError(
        'A template of face profile "${profile.id}" has a non-finite number.',
      );
    }
    return _frozen(profile);
  }

  /// All enrolled people, as an unmodifiable snapshot that later changes to the
  /// store do not affect. Empty when nothing is enrolled or loaded.
  List<FaceProfile> get all => List<FaceProfile>.unmodifiable(_cache);

  /// Whether nobody is enrolled (or nothing has been loaded yet).
  bool get isEmpty => _cache.isEmpty;

  /// Number of enrolled people.
  int get count => _cache.length;

  /// Returns the enrolled profile with [id], or null.
  FaceProfile? byId(String id) {
    for (final p in _cache) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// Appends [profile] and persists.
  ///
  /// Throws [ArgumentError] if a template holds a NaN or infinite number.
  Future<void> add(FaceProfile profile) async {
    final added = _validated(profile);
    await _change((profiles) => profiles.add(added));
  }

  /// Replaces the profile with the same id (or appends if not found) and
  /// persists.
  ///
  /// Throws [ArgumentError] if a template holds a NaN or infinite number.
  Future<void> update(FaceProfile profile) async {
    final updated = _validated(profile);
    await _change((profiles) => _put(profiles, updated));
  }

  static void _put(List<FaceProfile> profiles, FaceProfile profile) {
    final idx = profiles.indexWhere((p) => p.id == profile.id);
    if (idx >= 0) {
      profiles[idx] = profile;
    } else {
      profiles.add(profile);
    }
  }

  /// Returns the already-enrolled person whose closest template matches any of
  /// [probes] at or above [threshold] (the best such match), or null if this is
  /// a new face. Used to detect re-enrollment of the same person.
  FaceProfile? findDuplicate(List<List<double>> probes, double threshold) {
    FaceProfile? best;
    double bestSim = -1;
    for (final profile in _cache) {
      for (final probe in probes) {
        final s = FaceRecognitionUtil.bestSimilarity(probe, profile.templates);
        if (s > bestSim) {
          bestSim = s;
          best = profile;
        }
      }
    }
    return (best != null && bestSim >= threshold) ? best : null;
  }

  /// Merges [newTemplates] (and optionally a new [photoPath]) into [existing],
  /// capping the template count, persists, and returns the updated profile.
  ///
  /// The templates are added to those currently stored for that id, so merges
  /// from an outdated [existing] do not undo each other. Throws [ArgumentError]
  /// if a template holds a NaN or infinite number.
  Future<FaceProfile> mergeInto(
    FaceProfile existing, {
    required List<List<double>> newTemplates,
    String? photoPath,
  }) async {
    final base = _validated(existing.copyWith(photoPath: photoPath));
    final added = _validated(existing.copyWith(templates: newTemplates));
    late final FaceProfile updated;
    await _change((profiles) {
      final idx = profiles.indexWhere((p) => p.id == base.id);
      final current = idx >= 0 ? profiles[idx].templates : base.templates;
      final merged = [...current, ...added.templates];
      final capped = merged.length > maxTemplatesPerProfile
          ? merged.sublist(merged.length - maxTemplatesPerProfile)
          : merged;
      updated = _frozen(base.copyWith(templates: capped));
      _put(profiles, updated);
    });
    return updated;
  }

  /// Removes the profile with [id] (and deletes its photo file) and persists.
  Future<void> removeById(String id) =>
      _change((profiles) => profiles.removeWhere((p) => p.id == id));

  /// Removes every profile (and their photos), persists the empty state and
  /// deletes the copies kept of damaged files.
  Future<void> clear() => _change((profiles) => profiles.clear(), erase: true);

  /// Applies [change] to the stored profiles and persists the result. Photos of
  /// people it removed are deleted once that has succeeded, and so are all
  /// `.corrupt` copies when [erase] is set.
  Future<void> _change(
    void Function(List<FaceProfile> profiles) change, {
    bool erase = false,
  }) => _enqueue((file) async {
    final stored = await _read(file);
    final next = [...stored.profiles];
    change(next);
    await _write(file, next, backUpFirst: stored.damaged && !erase);
    _cache = next;
    _loaded = true;
    if (erase) await _deleteBackups(file);

    final ids = {for (final p in next) p.id};
    final photosInUse = {for (final p in next) p.photoPath};
    for (final p in stored.profiles) {
      if (!ids.contains(p.id) && !photosInUse.contains(p.photoPath)) {
        _deletePhoto(p.photoPath);
      }
    }
  });

  /// Replaces [file] in one step, so a crash leaves the old or the new content.
  static Future<void> _write(
    File file,
    List<FaceProfile> profiles, {
    required bool backUpFirst,
  }) async {
    final json = jsonEncode(profiles.map((p) => p.toJson()).toList());
    final temp = File('${file.path}.tmp');
    try {
      await temp.writeAsString(json, flush: true);
      if (backUpFirst) await _backUp(file);
      await _rename(temp, file.path);
    } catch (_) {
      try {
        await temp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// Renames over an existing file. On Windows that fails while another process
  /// (such as a virus scanner) briefly has the target open, so retry there.
  static Future<void> _rename(File from, String to) async {
    for (int attempt = 1; ; attempt++) {
      try {
        await from.rename(to);
        return;
      } on FileSystemException {
        if (!Platform.isWindows || attempt == 5) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 20 * attempt));
      }
    }
  }

  /// Copies [file] to the first free `.corrupt` name, unless an earlier copy
  /// already has the same content.
  static Future<void> _backUp(File file) async {
    final bytes = await file.readAsBytes();
    for (int i = 0; ; i++) {
      final backup = File('${file.path}.corrupt${i == 0 ? '' : '.$i'}');
      if (await FileSystemEntity.type(backup.path) ==
          FileSystemEntityType.notFound) {
        await backup.writeAsBytes(bytes, flush: true);
        return;
      }
      if (await backup.exists() &&
          _sameBytes(await backup.readAsBytes(), bytes)) {
        return;
      }
    }
  }

  static Future<void> _deleteBackups(File file) async {
    for (int i = 0; ; i++) {
      final backup = File('${file.path}.corrupt${i == 0 ? '' : '.$i'}');
      if (!await backup.exists()) return;
      await backup.delete();
    }
  }

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static void _deletePhoto(String path) {
    if (path.isEmpty) return;
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  static final RegExp _unsafeInFileName = RegExp(
    Platform.isWindows ? r'[/\\:*?"<>|\x00-\x1f]' : r'[/\\\x00-\x1f]',
  );

  /// Saves [image] as a JPEG under the app's documents `faces/` folder and
  /// returns the absolute path.
  ///
  /// The file is named after [id], with path separators and other characters a
  /// file name cannot hold percent-encoded.
  static Future<String> savePhoto(img.Image image, String id) async {
    final name = id.replaceAllMapped(
      _unsafeInFileName,
      (m) =>
          '%${m[0]!.codeUnitAt(0).toRadixString(16).toUpperCase().padLeft(2, '0')}',
    );
    final photo = await _fileInDocuments('faces/$name.jpg');
    if (!photo.parent.existsSync()) photo.parent.createSync(recursive: true);
    photo.writeAsBytesSync(img.encodeJpg(image, quality: 90));
    return photo.path;
  }

  /// Whether the stored profiles have been read, by [load] or by a change.
  bool get isLoaded => _loaded;
}
