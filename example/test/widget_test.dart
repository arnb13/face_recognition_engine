import 'package:face_recognition_engine_example/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('shows enabled Enroll and Detect buttons', (tester) async {
    await tester.pumpWidget(const ExampleApp());

    for (final label in ['Enroll', 'Detect']) {
      final button = find.ancestor(
        of: find.text(label),
        matching: find.bySubtype<FilledButton>(),
      );
      expect(button, findsOneWidget);
      expect(tester.widget<FilledButton>(button).enabled, isTrue);
    }
  });

  testWidgets('Detect asks for an enrollment first', (tester) async {
    await tester.pumpWidget(const ExampleApp());

    // Stays on the home page, so no camera or model is needed.
    await tester.tap(find.text('Detect'));
    await tester.pump();

    expect(find.text('Enroll someone first.'), findsOneWidget);
  });
}
