import 'dart:async';
import 'package:fa/ui/widgets/file_preview.dart';
import 'package:fa/ui/widgets/file_browser.dart';
import 'package:flutter/material.dart';
import 'package:fa_ui/fa_ui.dart' show FaChatHost, FaSpeechPlayback;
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
            speak: (text, {owner}) async => spoken = text,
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
            speak: (text, {owner}) async {},
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('filePreviewSpeak')), findsNothing);
  });

  testWidgets('speak action shows progress and toggles pause to stop', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    await env.writeFile('note.txt', 'Hello world');
    final completer = Completer<void>();
    var stopped = 0;
    FaChatHost.speechStopper = () async => stopped++;
    addTearDown(() {
      FaChatHost.speechStopper = null;
      FaSpeechPlayback.activeOwner.value = null;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FilePreviewSpeakAction(
            env: env,
            path: 'note.txt',
            name: 'note.txt',
            speak: (text, {owner}) async {
              FaSpeechPlayback.activeOwner.value = owner;
              await completer.future;
            },
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('filePreviewSpeak')));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    completer.complete();
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('filePreviewSpeak')));
    await tester.pumpAndSettle();
    expect(stopped, 1);
    expect(find.byIcon(Icons.volume_up_outlined), findsOneWidget);
  });

  testWidgets('markdown frontmatter renders metadata card', (tester) async {
    final env = MemoryExecutionEnv();
    await env.writeFile(
      '/docs/note.md',
      '---\ntitle: Sprint\nauthor: Ann\ntags: [a, b]\n---\n\n# Body',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FileBrowser(env: env, initialPath: '/docs'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('note.md'));
    await tester.pumpAndSettle();
    expect(find.text('Sprint'), findsOneWidget);
    expect(find.textContaining('author: Ann'), findsWidgets);
  });

  testWidgets('download action reports read failures and plugin failures', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    await env.writeFile('/docs/note.txt', 'payload');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FilePreviewDownloadAction(
            env: env,
            path: '/docs/missing.txt',
            name: 'missing.txt',
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('filePreviewDownload')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(FilePreviewDownloadAction), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FilePreviewDownloadAction(
            env: env,
            path: '/docs/note.txt',
            name: 'note.txt',
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('filePreviewDownload')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(FilePreviewDownloadAction), findsOneWidget);
  });
}
