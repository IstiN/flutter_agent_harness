import 'dart:typed_data';

import 'package:fa/ui/widgets/file_browser.dart';
import 'package:fa/ui/widgets/file_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_test/flutter_test.dart';

import 'drive/drive_sync_controller_lazy_test.dart' show CountingProvider;
import 'drive_sync_test_helper.dart' show testDriveIdentity, testDriveScope;

Widget _wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

Future<void> _tapDelete(WidgetTester tester, {required bool confirm}) async {
  await tester.tap(find.byKey(const ValueKey('filePreviewDelete')));
  await tester.pumpAndSettle();
  expect(find.textContaining('This cannot be undone.'), findsOneWidget);
  await tester.tap(
    find.byKey(
      ValueKey(
        confirm ? 'filePreviewDeleteConfirm' : 'filePreviewDeleteCancel',
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('cloud-only Markdown lists, hydrates for preview and deletes '
      'through the decorated env inline', (tester) async {
    final provider = CountingProvider()
      ..records['/drive/chats/A/readme.md'] = Uint8List.fromList(
        '# Cloud title\n'.codeUnits,
      );
    // Keep the browser on absolute env paths; session-cwd policy is owned by
    // the host and is deliberately not changed by this preview regression.
    final inner = MemoryExecutionEnv(cwd: '/workspace');
    final store = MemoryDriveSyncStore();
    final engine = DriveSyncEngine(
      provider: provider,
      store: store,
      env: inner,
      mode: DriveSyncMode.lazy,
    );
    await engine.pull(testDriveScope, testDriveIdentity);
    final env = HydratingEnv(
      inner: inner,
      engine: engine,
      scope: testDriveScope,
      identity: testDriveIdentity,
      sandboxRoot: '/',
    );
    await tester.pumpWidget(
      _wrap(FileBrowser(env: env, initialPath: '/chats/A')),
    );
    await tester.pumpAndSettle();

    expect(find.text('readme.md'), findsOneWidget);
    expect(provider.downloadCalls, 0, reason: 'listing is metadata-only');
    await tester.tap(find.text('readme.md'));
    await tester.pumpAndSettle();
    expect(find.byType(MarkdownBody), findsOneWidget);
    expect(provider.downloadCalls, 1);

    await _tapDelete(tester, confirm: false);
    expect(find.byType(MarkdownBody), findsOneWidget);
    expect((await store.load(testDriveScope.mountKey)).pending, isEmpty);

    await _tapDelete(tester, confirm: true);
    expect(find.byKey(const ValueKey('filePreviewHeader')), findsNothing);
    expect(
      (await inner.exists('/drive/chats/A/readme.md')).getOrThrow(),
      isFalse,
    );
    final pending = (await store.load(testDriveScope.mountKey)).pending;
    expect(pending, hasLength(1));
    expect(pending.single.delete, isTrue);
    expect(pending.single.path.absolute, '/drive/chats/A/readme.md');
    expect(provider.deleteCalls, 0, reason: 'the outbox owns remote deletion');
  });

  testWidgets('routed preview confirms/cancels delete, pops and reloads', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    await env.writeFile('/docs/note.txt', 'routed body');
    await tester.pumpWidget(
      _wrap(FileBrowser(env: env, initialPath: '/docs', inlinePreview: false)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('note.txt'));
    await tester.pumpAndSettle();
    expect(find.byType(FilePreviewScreen), findsOneWidget);

    await _tapDelete(tester, confirm: false);
    expect(find.byType(FilePreviewScreen), findsOneWidget);
    expect((await env.exists('/docs/note.txt')).getOrThrow(), isTrue);

    await _tapDelete(tester, confirm: true);
    expect(find.byType(FilePreviewScreen), findsNothing);
    expect((await env.exists('/docs/note.txt')).getOrThrow(), isFalse);
    expect(find.text('note.txt'), findsNothing, reason: 'listing reloaded');
  });

  testWidgets('missing delete refreshes stale listing with retry and close', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    await env.writeFile('/docs/stale.txt', 'first version');
    await tester.pumpWidget(_wrap(FileBrowser(env: env, initialPath: '/docs')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('stale.txt'));
    await tester.pumpAndSettle();

    await env.remove('/docs/stale.txt');
    await _tapDelete(tester, confirm: true);
    expect(find.textContaining('no longer available'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('filePreviewMissingRetry')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('filePreviewMissingClose')),
      findsOneWidget,
    );

    await env.writeFile('/docs/stale.txt', 'restored version');
    await tester.tap(find.byKey(const ValueKey('filePreviewMissingRetry')));
    await tester.pumpAndSettle();
    expect(find.textContaining('restored version'), findsOneWidget);

    await env.remove('/docs/stale.txt');
    await _tapDelete(tester, confirm: true);
    await tester.tap(find.byKey(const ValueKey('filePreviewMissingClose')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('filePreviewHeader')), findsNothing);
    expect(find.text('stale.txt'), findsNothing);
  });
}
