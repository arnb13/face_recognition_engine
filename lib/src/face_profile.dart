import 'package:flutter/foundation.dart' show listEquals;

/// One enrolled person: a name, an optional saved face photo and one or more
/// angle embeddings ("templates") used for matching.
class FaceProfile {
  /// Stable unique id for this person.
  final String id;

  /// Display name.
  final String name;

  /// Absolute path to the saved JPEG face photo (may be empty).
  final String photoPath;

  /// Multi-angle embeddings for this person.
  final List<List<double>> templates;

  /// Creates a profile. [templates] is kept by reference, not copied.
  const FaceProfile({
    required this.id,
    required this.name,
    required this.photoPath,
    required this.templates,
  });

  /// Returns a copy with the given values replaced.
  FaceProfile copyWith({
    String? id,
    String? name,
    String? photoPath,
    List<List<double>>? templates,
  }) {
    return FaceProfile(
      id: id ?? this.id,
      name: name ?? this.name,
      photoPath: photoPath ?? this.photoPath,
      templates: templates ?? this.templates,
    );
  }

  /// Whether [other] has the same id, name, photo path and templates.
  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! FaceProfile ||
        other.id != id ||
        other.name != name ||
        other.photoPath != photoPath ||
        other.templates.length != templates.length) {
      return false;
    }
    for (int i = 0; i < templates.length; i++) {
      if (!listEquals(templates[i], other.templates[i])) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(id, name, photoPath, templates.length);

  /// Converts to a map for `jsonEncode`, which throws if a template holds a NaN
  /// or infinite number.
  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'photoPath': photoPath,
    'templates': templates,
  };

  /// Restores a profile written by [toJson].
  ///
  /// Throws [FormatException] when `id` is not a string. Any other value of the
  /// wrong type gets a default, and a template that is not a list of finite
  /// numbers is left out.
  factory FaceProfile.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    if (id is! String) {
      throw const FormatException('A face profile needs a string "id"');
    }
    final name = json['name'];
    final photoPath = json['photoPath'];
    final templates = json['templates'];
    return FaceProfile(
      id: id,
      name: name is String ? name : 'Unknown',
      photoPath: photoPath is String ? photoPath : '',
      templates: [
        if (templates is List)
          for (final t in templates)
            if (t is List && t.every((n) => n is num && n.isFinite))
              [for (final n in t) (n as num).toDouble()],
      ],
    );
  }
}
