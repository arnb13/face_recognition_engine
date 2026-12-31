import 'package:camera/camera.dart';
import 'package:material_ui/material_ui.dart';

/// Provides default [MaterialLocalizations] when the host app has none.
///
/// An app still on `package:flutter/material.dart` provides that library's
/// localizations, which `material_ui` widgets can't see: without this an app
/// bar or dialog would throw there.
class MaterialLocalizationsFallback extends StatelessWidget {
  final Widget child;

  const MaterialLocalizationsFallback({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    if (Localizations.of<MaterialLocalizations>(
          context,
          MaterialLocalizations,
        ) !=
        null) {
      return child;
    }
    return Localizations.override(
      context: context,
      delegates: const [_AnyLocaleDelegate()],
      child: child,
    );
  }
}

/// English strings for every locale: the default delegate supports only `en`,
/// and is ignored, leaving no localizations at all, in any other.
class _AnyLocaleDelegate extends LocalizationsDelegate<MaterialLocalizations> {
  const _AnyLocaleDelegate();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<MaterialLocalizations> load(Locale locale) =>
      DefaultMaterialLocalizations.load(locale);

  @override
  bool shouldReload(_AnyLocaleDelegate old) => false;
}

/// The frame both camera screens share: title bar, preview with an overlay,
/// and whatever [children] they stack on top.
class CameraScreenScaffold extends StatelessWidget {
  final String title;
  final Color accent;

  /// The running camera, or null to show a spinner (or nothing on [failed]).
  final CameraController? controller;
  final bool failed;
  final CustomPainter? overlay;
  final List<Widget> children;

  const CameraScreenScaffold({
    super.key,
    required this.title,
    required this.accent,
    required this.controller,
    required this.failed,
    required this.overlay,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final controller = this.controller;
    return MaterialLocalizationsFallback(
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          iconTheme: IconThemeData(color: accent),
          title: Text(
            title,
            style: TextStyle(
              color: accent,
              fontWeight: FontWeight.bold,
              fontSize: 17,
            ),
          ),
        ),
        body: Stack(
          children: [
            if (controller != null)
              Center(
                child: CameraPreview(
                  controller,
                  child: CustomPaint(painter: overlay),
                ),
              )
            else if (!failed)
              const Center(child: CircularProgressIndicator()),
            ...children,
          ],
        ),
      ),
    );
  }
}

/// The rounded status line at the bottom of both screens.
class StatusPill extends StatelessWidget {
  final String text;
  final bool success;

  const StatusPill(this.text, {super.key, this.success = false});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    decoration: BoxDecoration(
      color: Colors.black54,
      borderRadius: BorderRadius.circular(20),
    ),
    child: Semantics(
      liveRegion: true,
      child: Text(
        text,
        // Without the percentage, which would be announced at every frame.
        semanticsLabel: text.replaceFirst(RegExp(r' \([^)]*%[^)]*\)$'), ''),
        // The texts are English, also in a right-to-left app.
        textDirection: TextDirection.ltr,
        textAlign: TextAlign.center,
        style: TextStyle(
          color: success ? Colors.green : Colors.white,
          fontWeight: FontWeight.w600,
        ),
      ),
    ),
  );
}
