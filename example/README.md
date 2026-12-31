# face_recognition_engine example

A small app with two buttons: **Enroll** captures a face from several angles,
and **Detect** checks liveness and matches a live face. Enrolled people are kept
in memory only.

## Running it

1. Add a MobileFaceNet model as `assets/mobilefacenet.tflite`. None is included;
   see [`assets/README.md`](assets/README.md).
2. Connect a real device and run:

   ```sh
   cd example
   flutter run
   ```

The app asks for camera permission on first use.

## Platform setup

Already done here, and needed in your own app too:

| File | Setting |
| --- | --- |
| `android/app/build.gradle.kts` | `minSdk = 24`, required by `flutter_litert` |
| `android/app/src/main/AndroidManifest.xml` | `android.permission.CAMERA` |
| `ios/Runner/Info.plist` | `NSCameraUsageDescription` |
| `ios/Runner.xcodeproj` | deployment target 15.5 (15.0 is the minimum) |

The iOS project has not been built for 2.0.0. It still needs the linker flags
and face detector resource bundle from the
[ML Kit plugin's iOS setup](https://pub.dev/packages/google_mlkit_face_detection#ios).

## What to expect

- **Enroll** asks you to look straight ahead, turn right, then turn left, and
  reports how many angles it captured.
- **Detect** asks for a blink or a smile, then shows the matched name and
  similarity. An unknown face stays on the camera screen with its best score.
