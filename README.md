# face_recognition_engine

On-device face recognition for Flutter: MobileFaceNet embeddings, cosine
matching, guided multi-angle enrollment, liveness checks and ready-made camera
screens. The package sends no face data off the device.

[![pub package](https://img.shields.io/pub/v/face_recognition_engine.svg)](https://pub.dev/packages/face_recognition_engine)
[![pub points](https://img.shields.io/pub/points/face_recognition_engine)](https://pub.dev/packages/face_recognition_engine/score)
[![likes](https://img.shields.io/pub/likes/face_recognition_engine)](https://pub.dev/packages/face_recognition_engine/score)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

| Identified (host-app UI) | Guided enrollment | Liveness challenge | Unknown face |
| --- | --- | --- | --- |
| ![Match dialog showing the identified person and similarity](screenshots/1-identified-result.jpg) | ![Enrollment camera tracking the face and prompting the next pose](screenshots/2-enroll-front.jpg) | ![Live recognition prompting the user to blink](screenshots/5-liveness-check.jpg) | ![Live recognition rejecting an unenrolled face as Unknown](screenshots/6-live-detection.jpg) |

## Requirements

| | |
| --- | --- |
| Flutter | 3.44 or newer (Dart 3.12) |
| Android | `minSdk` 24 |
| iOS | deployment target 15.0, with Swift Package Manager (required by ML Kit 1.x) |

## Setup

```yaml
dependencies:
  face_recognition_engine: ^2.0.0
  material_ui: ^1.0.0
```

**Android:** add the camera permission to `AndroidManifest.xml`:

```xml
<uses-permission android:name="android.permission.CAMERA" />
```

Then create `android/app/proguard-rules.pro` with this line. **Without it, face
detection works in debug but fails in release builds:**

```
-keep class * implements com.google.firebase.components.ComponentRegistrar { <init>(); }
```

**iOS:** add `NSCameraUsageDescription` to `Info.plist`, then follow the
[ML Kit plugin's iOS setup](https://pub.dev/packages/google_mlkit_face_detection#ios).
It asks for the `-ObjC` and `-all_load` linker flags, and for
`GoogleMVFaceDetectorResources.bundle` to be added to the Runner target by hand.
Also add `camera: 0.12.1` to your app's dependencies: `camera` 0.12.2 delivers
[sideways front-camera frames](https://github.com/flutter/flutter/issues/196204)
on iPhone 17 Pro models, and probably upside-down ones in landscape on others.

**Model:** none is bundled. Add a MobileFaceNet `.tflite` (112×112 RGB float
input, 192-value output) to your app and declare it:

```yaml
flutter:
  assets:
    - assets/mobilefacenet.tflite
```

Pass its key as `modelAsset`, or the raw bytes as `modelBytes`. See
[Model and license](#model-and-license) before picking one.

## Quick start

```dart
import 'package:face_recognition_engine/face_recognition_engine.dart';

const model = 'assets/mobilefacenet.tflite';

// Opens the guided camera. Null if the user backs out.
final enrolled = await FaceRecognitionKit.enroll(context, modelAsset: model);
if (enrolled == null || !context.mounted) return;

final alice = FaceProfile(
  id: 'alice',
  name: 'Alice',
  photoPath: '',
  templates: enrolled.templates,
);

// Opens the live camera, checks liveness, then matches.
// Null if the user backs out or gives up after a failed liveness check.
final match = await FaceRecognitionKit.detect(
  context,
  candidates: [alice],
  modelAsset: model,
);
if (match != null) print('${match.profile.name}: ${match.similarity}');
```

Both calls take a `config`: `RecognitionConfig` holds every threshold and
liveness option. To build your own UI, use `FaceRecognizer` directly.

## Storing people

`enroll` saves nothing. `FaceProfileStore` keeps profiles in one JSON file in
the app documents directory:

```dart
final store = FaceProfileStore();
await store.load();
await store.add(alice);
// Later: pass store.all as `candidates`.
```

Embeddings are biometric data, so check what your users and local law require:

- The file and photos are not encrypted. Android also backs them up to the user's
  Google Drive unless you
  [exclude them](https://developer.android.com/identity/data/autobackup).
- A damaged file is kept as `face_profiles.json.corrupt`, which may include people
  you remove later. `clear()` deletes it.
- ML Kit runs on the device but
  [reports usage metrics](https://developers.google.com/ml-kit/android-data-disclosure)
  to Google.

## Liveness and spoofing

By default `detect` asks for a blink or a smile, chosen at random. This helps
against printed photos, but it won't stop a determined attacker. For a passive check as well,
set `passiveSpoofEnabled: true` and pass your own model as `spoofModelAsset`.
If that model is missing or fails, the check is skipped and the face is still
matched.

## Upgrading from 1.x

- **Move your app to [`material_ui`](https://pub.dev/packages/material_ui).** The
  bundled screens now use it instead of `package:flutter/material.dart`.
- **Still on `flutter/material`?** The screens work, but they don't pick up your
  theme, so pass `accentColor`.
- **`InterpreterOptions` now comes from `flutter_litert`**, which replaces
  `tflite_flutter`. This matters only if you pass `options` to
  `FaceRecognizer.create`: add `flutter_litert` to your app. `GpuDelegateV2` no
  longer exists on Android.
- **Using ML Kit yourself?** Raise `google_mlkit_face_detection` to `^1.0.3`.
- **Remove the JVM-target block** the 1.x README had you add to
  `android/build.gradle.kts`, unless another plugin needs it.
- **Enrolled people:** Android enrollments stay valid if you keep the same model
  file. On iOS, enroll everyone again: 1.x cropped the wrong part of the frame.
- **`RecognitionResult.profile` is now null when nothing matched.**
- **`FaceProfileStore` changes show once they are saved**, so `await` them.
  `load()` throws if the file exists but can't be read.
- **Some mistakes now throw** instead of giving a wrong result: a face box outside
  the frame, a model of the wrong shape, NaN in a template, use after `dispose`.

## Limitations

- Enrollment can't tell that someone else took over if they never look straight at
  the camera. Have one person in front of it.
- On Android foldables whose inner screen is naturally landscape, frames may be
  analysed sideways.
- The texts on the bundled screens are in English only.
- Android and iOS only for the bundled screens. iOS has not been built or tested
  for 2.0.0.
- Accuracy depends on your model. Tune `matchThreshold` on your own data.
- Camera frames must be NV21 or BGRA8888. For anything else, pass an upright RGB
  image to `FaceRecognizer.embedFrame`, with the face box in that image's
  coordinates.

## Model and license

The package code is [MIT](LICENSE) licensed, © 2026 Nafis Hasrat Arnob.

The [MobileFaceNet architecture](https://arxiv.org/abs/1804.07573) is free to
implement, but trained weights carry their own license, and many copies online
have none, which means all rights are reserved. Before you ship a model, confirm
you have the rights to it, or train or convert one from a clearly licensed
implementation and keep its `LICENSE` file. The same applies to anti-spoofing
models such as
[Silent-Face-Anti-Spoofing](https://github.com/minivision-ai/Silent-Face-Anti-Spoofing).
