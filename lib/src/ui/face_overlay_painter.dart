import 'package:flutter/widgets.dart';

/// Draws a detected face rectangle on top of a `CameraPreview`. Shared by the
/// enrollment and detection screens.
class FaceBoxPainter extends CustomPainter {
  /// The face box, in the upright frame's coordinates.
  final Rect rect;

  /// Size of the upright frame.
  final Size imageSize;

  /// Whether the preview shows a mirror image of the frame, so the box has to
  /// be flipped to land on the face.
  final bool mirror;

  final Color color;

  const FaceBoxPainter({
    required this.rect,
    required this.imageSize,
    required this.mirror,
    required this.color,
  });

  /// Maps [rect] onto a preview of size [canvas].
  @visibleForTesting
  Rect boxOn(Size canvas) {
    final sx = canvas.width / imageSize.width;
    final sy = canvas.height / imageSize.height;
    final left = mirror ? imageSize.width - rect.right : rect.left;
    return Rect.fromLTWH(
      left * sx,
      rect.top * sy,
      rect.width * sx,
      rect.height * sy,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (imageSize.isEmpty) return;
    canvas.drawRRect(
      RRect.fromRectAndRadius(boxOn(size), const Radius.circular(8)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(covariant FaceBoxPainter oldDelegate) =>
      oldDelegate.rect != rect ||
      oldDelegate.imageSize != imageSize ||
      oldDelegate.mirror != mirror ||
      oldDelegate.color != color;
}
