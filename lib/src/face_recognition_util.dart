import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:camera/camera.dart';
import 'package:image/image.dart' as img;
import 'package:flutter_litert/flutter_litert.dart';

/// Pure, stateless helpers for face recognition: frame decoding, face cropping,
/// MobileFaceNet embedding and similarity scoring.
///
/// These are the low-level primitives the rest of the package is built on. Most
/// callers should use [FaceRecognizer] instead, which wires the model loading
/// and matching together, but these are exposed for advanced use.
class FaceRecognitionUtil {
  FaceRecognitionUtil._();

  /// Side length (px) of the square crop MobileFaceNet expects.
  static const int faceSize = 112;

  /// Length of the embedding vector MobileFaceNet produces.
  static const int embeddingLength = 192;

  /// `android.graphics.ImageFormat.NV21`, as reported by `CameraImage.format.raw`.
  static const int rawFormatNv21 = 17;

  /// `kCVPixelFormatType_32BGRA`, as reported by `CameraImage.format.raw`.
  static const int rawFormatBgra8888 = 1111970369;

  /// Decodes a single-plane NV21 [CameraImage] to an RGB [img.Image].
  ///
  /// This is the typical format delivered by `CameraController` image streams
  /// on Android when configured with `ImageFormatGroup.nv21`.
  ///
  /// Throws [ArgumentError] when the buffer is too short for the frame size;
  /// [cameraImageToImage] returns null instead.
  static img.Image nv21ToImage(CameraImage image) {
    return _decodeNv21(image) ??
        (throw ArgumentError(
          'Incomplete NV21 frame: ${_describeFrame(image)}',
        ));
  }

  static String _describeFrame(CameraImage image) =>
      '${image.width}x${image.height}, planes: ['
      '${image.planes.map((p) => '${p.bytes.length} bytes, ${p.bytesPerRow} per row').join('; ')}]';

  /// Decodes NV21, or returns null when the buffer cannot hold the frame.
  static img.Image? _decodeNv21(CameraImage image) {
    final int width = image.width;
    final int height = image.height;
    if (width <= 0 || height <= 0 || image.planes.isEmpty) return null;
    final Uint8List bytes = image.planes.first.bytes;
    final int yStride = image.planes.first.bytesPerRow;
    if (yStride < width) return null;
    final int uvStart = yStride * height;
    final int uvBytes = bytes.length - uvStart;

    // One V,U pair covers 2x2 pixels, so an odd width needs one byte more than
    // the luma row. Writers whose luma stride has no room for it either widen
    // the chroma rows or drop the last pair; the buffer length tells which.
    int pairs = (width + 1) >> 1;
    int uvStride = yStride;
    if (yStride < pairs * 2) {
      uvStride = pairs * 2;
      if (uvBytes < uvStride * ((height + 1) >> 1) && width > 1) {
        pairs = width >> 1;
        uvStride = pairs * 2;
      }
    }
    // The last chroma row may come without its padding, and an odd height may
    // come without its last chroma row; the row above is reused for it.
    final int rowBytes = pairs * 2;
    if (uvBytes < rowBytes) return null;
    final int uvRows = min(
      (height + 1) >> 1,
      (uvBytes - rowBytes) ~/ uvStride + 1,
    );
    if (uvRows < height >> 1) return null;

    final out = img.Image(width: width, height: height);

    for (int y = 0; y < height; y++) {
      final int yRow = y * yStride;
      final int uvRow = uvStart + min(y >> 1, uvRows - 1) * uvStride;
      for (int x = 0; x < width; x++) {
        final int yVal = bytes[yRow + x] & 0xff;
        final int uvIndex = uvRow + min(x >> 1, pairs - 1) * 2;
        final int v = (bytes[uvIndex] & 0xff) - 128;
        final int u = (bytes[uvIndex + 1] & 0xff) - 128;

        final int r = (yVal + 1.370705 * v).round().clamp(0, 255);
        final int g = (yVal - 0.337633 * u - 0.698001 * v).round().clamp(
          0,
          255,
        );
        final int b = (yVal + 1.732446 * u).round().clamp(0, 255);

        out.setPixelRgb(x, y, r, g, b);
      }
    }
    return out;
  }

  /// Decodes a single-plane BGRA8888 [CameraImage] to an RGB [img.Image].
  ///
  /// This is the format `CameraController` delivers on iOS when configured
  /// with `ImageFormatGroup.bgra8888`. Rows may be padded, so the plane's
  /// `bytesPerRow` is honoured rather than assuming `width * 4`.
  ///
  /// Throws [ArgumentError] when the buffer is too short for the frame size;
  /// [cameraImageToImage] returns null instead.
  static img.Image bgra8888ToImage(CameraImage image) {
    return _decodeBgra8888(image) ??
        (throw ArgumentError(
          'Incomplete BGRA8888 frame: ${_describeFrame(image)}',
        ));
  }

  /// Decodes BGRA8888, or returns null when the buffer cannot hold the frame.
  static img.Image? _decodeBgra8888(CameraImage image) {
    final int width = image.width;
    final int height = image.height;
    if (width <= 0 || height <= 0 || image.planes.isEmpty) return null;
    final plane = image.planes.first;
    final Uint8List bytes = plane.bytes;
    final int stride = plane.bytesPerRow;
    // The last row may come without its padding.
    if (stride < width * 4 ||
        bytes.length < stride * (height - 1) + width * 4) {
      return null;
    }

    final out = img.Image(width: width, height: height);

    for (int y = 0; y < height; y++) {
      final int row = y * stride;
      for (int x = 0; x < width; x++) {
        final int i = row + (x << 2);
        // Byte order is B, G, R, A.
        out.setPixelRgb(x, y, bytes[i + 2], bytes[i + 1], bytes[i]);
      }
    }
    return out;
  }

  /// Decodes a streamed [CameraImage] to RGB, choosing the decoder from the
  /// frame's platform pixel format: NV21 on Android, BGRA8888 on iOS.
  ///
  /// Returns null for any other format, and for a frame whose buffer is too
  /// short for its size, so callers can skip the frame instead of feeding the
  /// model mis-decoded pixels.
  ///
  /// The returned image is not rotated. Android frames are in the sensor's
  /// orientation: rotate them upright before cropping with a box from an
  /// upright-oriented detector. On iOS the camera plugin has already rotated
  /// the frame, so do not rotate it again.
  static img.Image? cameraImageToImage(CameraImage image) {
    if (image.planes.isEmpty) return null;

    // Dispatch on the raw platform constant, not `format.group`: the camera
    // plugin maps Android's NV21 (17) to ImageFormatGroup.unknown, so the
    // group alone cannot tell NV21 apart from an unsupported format.
    final raw = image.format.raw;
    if (raw == rawFormatNv21) return _decodeNv21(image);
    if (raw == rawFormatBgra8888) return _decodeBgra8888(image);

    // Unfamiliar raw value: fall back to the comparable group where it is
    // specific enough to identify the layout.
    switch (image.format.group) {
      case ImageFormatGroup.nv21:
        return _decodeNv21(image);
      case ImageFormatGroup.bgra8888:
        return _decodeBgra8888(image);
      default:
        return null;
    }
  }

  /// Crops the part of [box] that lies inside [frame] and resizes it to the
  /// model's expected [faceSize]x[faceSize] input.
  ///
  /// Throws [ArgumentError] when [box] is empty, has non-finite edges or lies
  /// wholly outside [frame], as there is no face to crop then.
  static img.Image cropFace(img.Image frame, Rect box) {
    if (!box.isFinite ||
        box.isEmpty ||
        box.right <= 0 ||
        box.bottom <= 0 ||
        box.left >= frame.width ||
        box.top >= frame.height) {
      throw ArgumentError.value(
        box,
        'box',
        'Must overlap the ${frame.width}x${frame.height} frame',
      );
    }
    final double left = max(box.left, 0);
    final double top = max(box.top, 0);
    final int x = left.toInt();
    final int y = top.toInt();
    final int w = (box.right - left).toInt().clamp(1, frame.width - x);
    final int h = (box.bottom - top).toInt().clamp(1, frame.height - y);

    final img.Image crop = img.copyCrop(frame, x: x, y: y, width: w, height: h);
    return img.copyResize(crop, width: faceSize, height: faceSize);
  }

  /// Converts a face image to the normalized float input tensor expected by
  /// MobileFaceNet.
  ///
  /// [image] should be [faceSize]x[faceSize], as [cropFace] returns; any other
  /// size is resized to that first. Grayscale images are used as gray RGB.
  /// Throws [ArgumentError] when [image] has no pixels.
  static Float32List imageToByteListFloat32(img.Image image) {
    if (image.width <= 0 || image.height <= 0) {
      throw ArgumentError.value(image, 'image', 'Has no pixels');
    }
    if (image.width != faceSize || image.height != faceSize) {
      image = img.copyResize(image, width: faceSize, height: faceSize);
    }
    if (!image.hasPalette && image.format != img.Format.uint8) {
      image = image.convert(format: img.Format.uint8);
    }
    final bool gray = image.numChannels < 3;
    final buffer = Float32List(1 * faceSize * faceSize * 3);
    int index = 0;
    for (int y = 0; y < faceSize; y++) {
      for (int x = 0; x < faceSize; x++) {
        final pixel = image.getPixel(x, y);
        buffer[index++] = (pixel.r - 127.5) / 127.5;
        buffer[index++] = ((gray ? pixel.r : pixel.g) - 127.5) / 127.5;
        buffer[index++] = ((gray ? pixel.r : pixel.b) - 127.5) / 127.5;
      }
    }
    return buffer;
  }

  /// Runs [interpreter] on a face [image] and returns the embedding vector.
  ///
  /// See [imageToByteListFloat32] for how images of other sizes are handled.
  /// Throws [StateError] when the model does not turn a
  /// `[1, 112, 112, 3]` float input into [embeddingLength] floats.
  static List<double> embed(Interpreter interpreter, img.Image image) {
    final input = imageToByteListFloat32(
      image,
    ).reshape([1, faceSize, faceSize, 3]);
    final output = List.generate(1, (_) => List.filled(embeddingLength, 0.0));
    try {
      interpreter.run(input, output);
      // A mismatched output surfaces as either of these, depending on whether
      // its shape or its element type is wrong.
    } on ArgumentError catch (e) {
      throw StateError('$_modelRequirement ($e)');
    } on TypeError catch (e) {
      throw StateError('$_modelRequirement ($e)');
    }
    if (output[0].length != embeddingLength) {
      throw StateError('$_modelRequirement (got ${output[0].length} values)');
    }
    return output[0].map((e) => e.toDouble()).toList();
  }

  static const String _modelRequirement =
      'The model must map a [1, $faceSize, $faceSize, 3] float input to a '
      '[1, $embeddingLength] float embedding.';

  /// Cosine similarity between two equal-length vectors, in `[-1, 1]`.
  ///
  /// Never NaN: vectors that cannot be compared (different lengths, empty,
  /// all zero, or with non-finite values) score -1.
  static double cosineSimilarity(List<double> a, List<double> b) {
    if (a.length != b.length) return -1;
    double dot = 0, na = 0, nb = 0;
    for (int i = 0; i < a.length; i++) {
      dot += a[i] * b[i];
      na += a[i] * a[i];
      nb += b[i] * b[i];
    }
    if (na == 0 || nb == 0 || !na.isFinite || !nb.isFinite) return -1;
    return (dot / (sqrt(na) * sqrt(nb))).clamp(-1.0, 1.0);
  }

  /// Best (max) cosine similarity of [probe] against any enrolled
  /// [templates]. Returns -1 when no template can be compared with it.
  static double bestSimilarity(
    List<double> probe,
    List<List<double>> templates,
  ) {
    double best = -1;
    for (final t in templates) {
      final s = cosineSimilarity(probe, t);
      if (s > best) best = s;
    }
    return best;
  }
}
