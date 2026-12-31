import 'dart:convert';
import 'dart:io';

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
/// A file that is damaged, wholly or in part, is copied to `<fileName>.corrupt`
/// (then `.corrupt.1`, …) before it is first replaced. These copies may hold
/// face embeddings. Only [clear] deletes them.
///
/// This is intentionally instance-based (rather than the static singleton the
/// original app used) so apps can keep separate stores, test against temp
/// directories, and avoid global state.
class FaceProfileStore {
  /// Upper bound on stored templates per person, so repeated re-enrollment
  /// doesn't grow a profile without limit. Oldest templates are dropped first.
  static const int maxTemplatesPerProfile = 12;

  /// Name of the JSON file under the app documents directory.
  final String fileName;

  List<FaceProfile> _cache = <FaceProfile>[];
  bool _loaded = false;

  /// Whether [_cache] includes what the file holds, so may replace it.
  bool _synced = false;

  /// Whether the file holds something that [_cache] does not.
  bool _damaged = false;

  /// Changes made to [_cache] whose write has not started yet.
  final List<void Function(List<FaceProfile>)> _unsaved = [];

  /// The last queued file operation; never completes with an error.
  Future<void> _queue = Future<void>.value();

  FaceProfileStore({this.fileName = 'face_profiles.json'});

  Future<File> _storeFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/$fileName');
  }

  /// Runs [action] once all earlier file operations have ended.
  Future<void> _enqueue(Future<void> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Loads persisted profiles into memory. Safe to call more than once.
  ///
  /// Damaged entries are skipped. A file that can't be read counts as empty, but
  /// is not replaced: changes fail for as long as it can't be read.
  Future<void> load() => _enqueue(() async {
    try {
      await _read();
    } catch (_) {
      _setCache(<FaceProfile>[]);
      _synced = false;
    }
    _loaded = true;
  });

  Future<void> _read() async {
    final f = await _storeFile();
    final profiles = <FaceProfile>[];
    var damaged = false;
    if (f.existsSync()) {
      final bytes = await f.readAsBytes();
      try {
        final raw = utf8.decode(bytes);
        final entries = raw.trim().isEmpty ? const [] : jsonDecode(raw) as List;
        for (final e in entries) {
          try {
            profiles.add(FaceProfile.fromJson(e as Map<String, dynamic>));
          } catch (_) {
            damaged = true;
          }
        }
      } catch (_) {
        damaged = true;
      }
    }
    _setCache(profiles);
    _damaged = damaged;
    _synced = true;
  }

  /// Replaces the profiles in memory, except for changes not written yet.
  void _setCache(List<FaceProfile> profiles) {
    for (final change in _unsaved) {
      change(profiles);
    }
    _cache = profiles;
  }

  /// All enrolled people. Empty when nothing is enrolled.
  List<FaceProfile> get all => List<FaceProfile>.unmodifiable(_cache);

  bool get isEmpty => _cache.isEmpty;

  int get count => _cache.length;

  /// Returns the enrolled profile with [id], or null.
  FaceProfile? byId(String id) {
    for (final p in _cache) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// Appends [profile] and persists.
  Future<void> add(FaceProfile profile) =>
      _change((profiles) => profiles.add(profile));

  /// Replaces the profile with the same id (or appends if not found) and
  /// persists.
  Future<void> update(FaceProfile profile) => _change((profiles) {
    final idx = profiles.indexWhere((p) => p.id == profile.id);
    if (idx >= 0) {
      profiles[idx] = profile;
    } else {
      profiles.add(profile);
    }
  });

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
  Future<FaceProfile> mergeInto(
    FaceProfile existing, {
    required List<List<double>> newTemplates,
    String? photoPath,
  }) async {
    final merged = [...existing.templates, ...newTemplates];
    final capped = merged.length > maxTemplatesPerProfile
        ? merged.sublist(merged.length - maxTemplatesPerProfile)
        : merged;
    final updated = existing.copyWith(
      photoPath: photoPath ?? existing.photoPath,
      templates: capped,
    );
    await update(updated);
    return updated;
  }

  /// Removes the profile with [id] (and deletes its photo file) and persists.
  Future<void> removeById(String id) => _change((profiles) {
    for (final p in profiles.where((p) => p.id == id)) {
      _deletePhoto(p.photoPath);
    }
    profiles.removeWhere((p) => p.id == id);
  });

  /// Removes every profile (and their photos), persists the empty state and
  /// deletes the copies kept of damaged files.
  Future<void> clear() => _change((profiles) {
    for (final p in profiles) {
      _deletePhoto(p.photoPath);
    }
    profiles.clear();
  }, erase: true);

  /// Applies [change] in memory at once, then persists. If the file has not been
  /// read yet, it is first, and [change] is applied to what it holds as well.
  Future<void> _change(
    void Function(List<FaceProfile> profiles) change, {
    bool erase = false,
  }) {
    change(_cache);
    _unsaved.add(change);
    return _enqueue(() => _persist(erase: erase));
  }

  Future<void> _persist({required bool erase}) async {
    final f = await _storeFile();
    if (!_synced) await _read();
    if (_damaged && !erase && f.existsSync()) {
      await f.copy(_backups(f).free.path);
    }
    _damaged = false;
    _unsaved.clear();
    await f.writeAsString(jsonEncode(_cache.map((p) => p.toJson()).toList()));
    if (erase) {
      for (final backup in _backups(f).taken) {
        await backup.delete();
      }
    }
  }

  /// The copies made of damaged versions of [f], and the next name for one.
  static ({List<File> taken, File free}) _backups(File f) {
    final taken = <File>[];
    while (true) {
      final n = taken.length;
      final file = File('${f.path}.corrupt${n == 0 ? '' : '.$n'}');
      if (!file.existsSync()) return (taken: taken, free: file);
      taken.add(file);
    }
  }

  void _deletePhoto(String path) {
    if (path.isEmpty) return;
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  /// Saves [image] as a JPEG under the app's documents `faces/` folder and
  /// returns the absolute path. Path separators in [id] are percent-encoded.
  static Future<String> savePhoto(img.Image image, String id) async {
    final dir = await getApplicationDocumentsDirectory();
    final facesDir = Directory('${dir.path}/faces');
    if (!facesDir.existsSync()) facesDir.createSync(recursive: true);
    final name = id.replaceAll('/', '%2F').replaceAll(r'\', '%5C');
    final path = '${facesDir.path}/$name.jpg';
    File(path).writeAsBytesSync(img.encodeJpg(image, quality: 90));
    return path;
  }

  /// Whether [load] has completed at least once.
  bool get isLoaded => _loaded;
}
