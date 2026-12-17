import 'package:fa/ui/widgets/file_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('speak action narrates the frontmatter-stripped note text', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    await env.writeFile(
      'n_0002.md',
      '---\ntitle: "Title"\ntags: ["#a"]\n---\n\n# Note\n\n**Hello** world.',
    );
    String? spoken;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FilePreviewSpeakAction(
            env: env,
            path: 'n_0002.md',
            name: 'n_0002.md',
            speak: (text) async => spoken = text,
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('filePreviewSpeak')));
    await tester.pumpAndSettle();
    expect(spoken, 'Note Hello world.');
  });

  testWidgets('speak action is hidden for non-text files', (tester) async {
    final env = MemoryExecutionEnv();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FilePreviewSpeakAction(
            env: env,
            path: 'photo.png',
            name: 'photo.png',
            speak: (text) async {},
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('filePreviewSpeak')), findsNothing);
  });
}
