import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';

const Map<DeviceOrientation, int> _orientations = {
  DeviceOrientation.portraitUp: 0,
  DeviceOrientation.landscapeLeft: 90,
  DeviceOrientation.portraitDown: 180,
  DeviceOrientation.landscapeRight: 270,
};

/// An ML Kit [InputImage] for a camera frame, with what is needed to relate
/// the face boxes ML Kit returns to the frame's pixels.
class CameraInputImage {
  /// The image to hand to the face detector.
  final InputImage inputImage;

  /// Clockwise degrees to rotate the decoded frame by to make it upright.
  final int rotationDegrees;

  /// Size of the upright frame. ML Kit's face boxes are in this space.
  final Size uprightSize;

  /// Whether the frame's pixels are already mirrored, as a selfie preview is.
  final bool pixelsMirrored;

  const CameraInputImage({
    required this.inputImage,
    required this.rotationDegrees,
    required this.uprightSize,
    required this.pixelsMirrored,
  });
}

/// Builds the ML Kit [InputImage] for a streamed [image], or returns null when
/// the frame's format or orientation is unsupported.
///
/// The platforms differ. Android delivers frames as the sensor sees them, so
/// they need rotating and are never mirrored. iOS delivers them upright, and
/// mirrored for the front camera, whatever `sensorOrientation` says.
CameraInputImage? inputImageFromCameraImage(
  CameraImage image,
  CameraDescription camera,
  DeviceOrientation deviceOrientation,
) {
  final isIOS = defaultTargetPlatform == TargetPlatform.iOS;
  final isFront = camera.lensDirection == CameraLensDirection.front;

  var degrees = 0;
  if (!isIOS) {
    final device = _orientations[deviceOrientation]!;
    degrees = isFront
        ? (camera.sensorOrientation + device) % 360
        : (camera.sensorOrientation - device + 360) % 360;
  }
  final rotation = InputImageRotationValue.fromRawValue(degrees);
  if (rotation == null) return null;

  final format = InputImageFormatValue.fromRawValue(image.format.raw);
  if (format != (isIOS ? InputImageFormat.bgra8888 : InputImageFormat.nv21)) {
    return null;
  }
  if (image.planes.length != 1) return null;

  final plane = image.planes.first;
  final size = Size(image.width.toDouble(), image.height.toDouble());
  return CameraInputImage(
    inputImage: InputImage.fromBytes(
      bytes: plane.bytes,
      metadata: InputImageMetadata(
        size: size,
        rotation: rotation,
        format: format!,
        bytesPerRow: plane.bytesPerRow,
      ),
    ),
    rotationDegrees: degrees,
    uprightSize: degrees % 180 == 0 ? size : size.flipped,
    pixelsMirrored: isIOS && isFront,
  );
}
