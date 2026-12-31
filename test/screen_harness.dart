import 'dart:async';

import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:face_recognition_engine/face_recognition_engine.dart';
import 'package:face_recognition_engine/src/ui/face_camera_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_litert/flutter_litert.dart';
import 'package:flutter_test/flutter_test.dart';

/// A camera that is driven by the test. Records what the screens ask of it.
class FakeCamera extends CameraPlatform {
  List<CameraDescription> cameras = const [
    CameraDescription(
      name: 'front',
      lensDirection: CameraLensDirection.front,
      sensorOrientation: 270,
    ),
  ];

  /// When set, `availableCameras` waits for it.
  Completer<void>? listing;

  /// When set, opening the camera throws it.
  CameraException? openError;

  /// When set, disposing a camera waits for it.
  Completer<void>? disposing;

  /// `create 1`, `dispose 1`, ... in the order they completed.
  final List<String> log = [];
  final Set<int> open = {};
  int _nextId = 0;
  StreamController<CameraImageData>? _frames;

  bool get streaming => _frames?.hasListener ?? false;

  @override
  Future<List<CameraDescription>> availableCameras() async {
    await listing?.future;
    return cameras;
  }

  @override
  Future<int> createCameraWithSettings(
    CameraDescription description,
    MediaSettings settings,
  ) async {
    if (openError != null) throw openError!;
    final id = ++_nextId;
    open.add(id);
    log.add('create $id');
    return id;
  }

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {}

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int cameraId) =>
      Stream.value(
        CameraInitializedEvent(
          cameraId,
          720,
          480,
          ExposureMode.auto,
          false,
          FocusMode.auto,
          false,
        ),
      );

  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) =>
      StreamController<CameraErrorEvent>().stream;

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      const Stream.empty();

  @override
  bool supportsImageStreaming() => true;

  @override
  Stream<CameraImageData> onStreamedFrameAvailable(
    int cameraId, {
    CameraImageStreamOptions? options,
  }) => (_frames = StreamController<CameraImageData>(
    // Completes under the test's fake clock, unlike the default.
    onCancel: () async {},
  )).stream;

  @override
  Widget buildPreview(int cameraId) => const SizedBox.expand();

  @override
  Future<void> dispose(int cameraId) async {
    await disposing?.future;
    open.remove(cameraId);
    log.add('dispose $cameraId');
  }

  void send(CameraImageData frame) => _frames!.add(frame);
}

/// A grey sensor frame in the layout Android streams.
CameraImageData nv21Frame({int width = 72, int height = 48}) => CameraImageData(
  format: const CameraImageFormat(ImageFormatGroup.nv21, raw: 17),
  width: width,
  height: height,
  planes: [
    CameraImagePlane(
      bytes: Uint8List(width * height * 3 ~/ 2)
        ..fillRange(0, width * height * 3 ~/ 2, 128),
      bytesPerRow: width,
    ),
  ],
);

/// An upright portrait frame in the layout iOS streams, coloured per pixel.
CameraImageData bgraFrame(int Function(int x, int y) red) {
  const width = 48, height = 72;
  final bytes = Uint8List(width * height * 4);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      bytes[(y * width + x) * 4 + 2] = red(x, y);
    }
  }
  return CameraImageData(
    format: const CameraImageFormat(ImageFormatGroup.bgra8888, raw: 1111970369),
    width: width,
    height: height,
    planes: [CameraImagePlane(bytes: bytes, bytesPerRow: width * 4)],
  );
}

/// A face as ML Kit's method channel reports it.
Map<String, dynamic> face({
  Rect box = const Rect.fromLTWH(8, 12, 32, 40),
  int? id = 1,
  double eyes = 0.9,
  double smile = 0,
  double yaw = 0,
  double pitch = 0,
}) => {
  'rect': {
    'left': box.left,
    'top': box.top,
    'right': box.right,
    'bottom': box.bottom,
  },
  'headEulerAngleX': pitch,
  'headEulerAngleY': yaw,
  'headEulerAngleZ': 0.0,
  'leftEyeOpenProbability': eyes,
  'rightEyeOpenProbability': eyes,
  'smilingProbability': smile,
  'trackingId': id,
  'landmarks': <String, dynamic>{},
  'contours': <String, dynamic>{},
};

/// Stands in for the native interpreter: returns [output] and keeps the input.
class FakeInterpreter implements Interpreter {
  List<double> output = _unit(0);

  /// Returned one by one before [output] is.
  List<List<double>> outputs = [];
  int runs = 0;
  bool closed = false;
  Object? lastInput;

  @override
  void run(Object input, Object output) {
    if (closed) throw StateError('native use after free');
    runs++;
    lastInput = input;
    final row = (output as List).first as List;
    final next = outputs.isEmpty ? this.output : outputs.removeAt(0);
    for (var i = 0; i < row.length; i++) {
      row[i] = next[i];
    }
  }

  @override
  void close() {
    if (closed) throw StateError('closed twice');
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

List<double> _unit(int axis) =>
    List.generate(192, (i) => i == axis ? 1.0 : 0.0);

/// A synthetic embedding: a unit vector along [axis].
List<double> unitVector(int axis) => _unit(axis);

/// Everything the screens touch outside Dart, faked.
class Harness {
  FakeCamera camera = FakeCamera();
  final FakeInterpreter interpreter = FakeInterpreter();

  /// ML Kit's answer to the next frames.
  List<Map<String, dynamic>> faces = [];

  /// When set, ML Kit's answer waits for it.
  Completer<void>? detecting;

  /// When set, ML Kit fails with it.
  PlatformException? detectError;
  Completer<void>? loading;
  int detections = 0;
  int detectorCloses = 0;
  Map<dynamic, dynamic>? lastImage;

  static const _mlkit = MethodChannel('google_mlkit_face_detector');

  void install() {
    CameraPlatform.instance = camera;
    FaceCameraSession.resetForTest();
    // Unknown, so that only the reported orientation counts.
    TestWidgetsFlutterBinding.ensureInitialized()
            .platformDispatcher
            .displays
            .first
            .size =
        Size.zero;
    createRecognizer = (_) async {
      await loading?.future;
      return FaceRecognizer.withInterpreter(interpreter);
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_mlkit, (call) async {
          if (call.method == 'vision#closeFaceDetector') {
            detectorCloses++;
            return null;
          }
          detections++;
          lastImage = (call.arguments as Map)['imageData'] as Map;
          final answer = faces;
          await detecting?.future;
          if (detectError != null) throw detectError!;
          return answer;
        });
    addTearDown(() {
      createRecognizer = defaultCreateRecognizer;
      createSpoofDetector = defaultCreateSpoofDetector;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_mlkit, null);
    });
  }

  /// Streams one frame in which ML Kit sees [seen], and lets it be processed.
  Future<void> frame(
    WidgetTester tester,
    List<Map<String, dynamic>> seen, {
    CameraImageData? image,
  }) async {
    faces = seen;
    camera.send(image ?? nv21Frame());
    await settle(tester);
  }

  /// Lets pending futures and the frames they schedule run, without needing
  /// the endless spinner to stop.
  static Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump();
    }
  }
}
