import 'dart:typed_data';

import '../face_profile.dart';

/// Result of a guided enrollment session.
///
/// The package does not persist anything — it hands you the captured
/// [templates] (one embedding per guided angle) and an optional [photoJpg] of
/// the front pose. Store them however you like, e.g. wrapped in a
/// [FaceProfile].
class EnrollmentResult {
  /// One embedding per captured angle.
  final List<List<double>> templates;

  /// JPEG bytes of a roomy crop of the front pose, or null if none captured.
  ///
  /// These are encoded: write them to a file as they are. To use
  /// `FaceProfileStore.savePhoto`, decode them first with `decodeJpg` from
  /// `package:image`, which this package does not re-export.
  final Uint8List? photoJpg;

  /// Creates a result.
  const EnrollmentResult({required this.templates, this.photoJpg});
}

/// Result of a successful recognition: the matched [profile] and the cosine
/// [similarity] of the match. `detect` returns null instead of this when the
/// user cancels or the liveness check fails.
class DetectionResult {
  /// The person recognised.
  final FaceProfile profile;

  /// Cosine similarity of the match, at least the configured threshold.
  final double similarity;

  /// Creates a result.
  const DetectionResult({required this.profile, required this.similarity});
}
