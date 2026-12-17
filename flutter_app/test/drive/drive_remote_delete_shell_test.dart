// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Shell-facing selection sync for cross-device deletes (post-#382):
///
/// * a remote Drive delete evicts the active chat, switches content to the
///   remaining loaded row, and keeps the sidebar selected id equal to the
///   manager's active id;
/// * local active deletion falls back in fresh persisted order, not map
///   insertion order, and the selected row equals the active id;
/// * a deleted/absent pending row can never mask the manager's active id.
@TestOn('vm')
library;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa_ui/fa_ui.dart'
    show buildFaTheme, debugFaGlassAlwaysFake, FaVisualDirection;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

final AgentConfig _config = AgentConfig(
  providerKind: 'test',
  modelId: 'test-model',
  baseUrl: 'https://example.com',
  apiKey: '',
);

StreamFunction _singleTextResponse(String text) {
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    final message = AssistantMessage(
      content: [TextContent(text: text)],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.now(),
    );
    stream.push(DoneEvent(reason: StopReason.stop, message: message));
    stream.end();
    return stream;
  };
}

AgentService _service(ExecutionEnv env) => AgentService(
  agent: Agent(
    model: Model(
      id: 'test-model',
      api: 'test-api',
      provider: 'test',
      baseUrl: 'https://example.com',
      contextWindow: 100000,
      maxTokens: 4096,
    ),
    systemPrompt: 'You are Fa.',
    streamFunction: _singleTextResponse('ok'),
    toolRegistry: ToolRegistry(const []),
  ),
  env: env,
  sessionsRoot: '/sessions',
  config: _config,
  watchExternalSessions: false,
  includeSharedSessionRoots: false,
);

Future<void> _pumpShell(
  WidgetTester tester,
  FlutterSessionManager manager,
) async {
  debugFaGlassAlwaysFake = true;
  addTearDown(() => debugFaGlassAlwaysFake = false);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildFaTheme(
        direction: FaVisualDirection.glass,
        brightness: Brightness.dark,
      ),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) => ProductConfigScope(
        productConfig: FaProductConfig.stock,
        child: child!,
      ),
      home: WideLayoutShell(manager: manager),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
  await tester.pump();
}

WideLayoutShellState _shell(WidgetTester tester) =>
    tester.state<WideLayoutShellState>(find.byType(WideLayoutShell));

void main() {
  setUpAll(() async {
    await initializeDateFormatting('en');
  });
  setUp(() => debugFaGlassAlwaysFake = true);
  tearDown(() => debugFaGlassAlwaysFake = false);

  Future<SessionMetadata> persist(
    JsonlSessionRepo repo,
    MemoryExecutionEnv env,
    String id,
    String text,
    int mtimeMs,
  ) async {
    final session = await repo.create(
      JsonlSessionCreateOptions(
        id: id,
        cwd: '/work',
        metadata: const {'agent': 'fa', 'model': 'test-model'},
      ),
    );
    await session.appendMessage(UserMessage.text(text));
    final metadata = await session.getMetadata();
    env.setMtime(metadata.path, mtimeMs);
    // Re-read after the mtime move so the metadata carries the listing stamp.
    return (await repo.list()).firstWhere((m) => m.id == id);
  }

  testWidgets('remote deletion of the active loaded session switches content '
      'to the fresh-order remaining row and keeps the selected row in sync', (
    tester,
  ) async {
    final env = MemoryExecutionEnv(cwd: '/');
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final manager = FlutterSessionManager(
      env: env,
      sessionsRoot: '/sessions',
      repo: repo,
      includeSharedSessionRoots: false,
    );
    final services = <AgentService>[];
    addTearDown(() async {
      manager.dispose();
      for (final service in services) {
        service.dispose();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
    });
    AgentService makeService() {
      final service = _service(env);
      services.add(service);
      return service;
    }

    final base = DateTime.now().millisecondsSinceEpoch - 60000;
    final keepB = await persist(repo, env, 'keep-b', 'older kept', base);
    final keepA = await persist(
      repo,
      env,
      'keep-a',
      'newer kept',
      base + 10000,
    );
    final gone = await persist(
      repo,
      env,
      'gone-active',
      'deleted chat',
      base + 20000,
    );
    // Insertion order keepA -> keepB -> gone (fresh order gone, keepA, keepB).
    final keepAService = makeService();
    await manager.openSession(
      keepA,
      config: _config,
      serviceFactory: () async => keepAService,
    );
    await manager.openSession(
      keepB,
      config: _config,
      serviceFactory: () async => makeService(),
    );
    final goneService = makeService();
    await manager.openSession(
      gone,
      config: _config,
      serviceFactory: () async => goneService,
    );

    await _pumpShell(tester, manager);
    final shell = _shell(tester);
    expect(shell.selectedSessionId, gone.id);
    expect(manager.activeId, gone.id);

    // The other device deleted `gone` from Drive; local disk reflects it.
    await repo.delete(gone, actor: 'remote-test');
    await shell.debugReloadActiveAfterRemoteChange();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(manager.activeId, keepA.id);
    expect(identical(manager.active!.service, keepAService), isTrue);
    expect(manager.active!.service.messages.last.content, 'newer kept');
    expect(shell.selectedSessionId, keepA.id);
    expect(shell.selectedSessionId, manager.activeId);
    expect(shell.pendingOpenId, isNull);
    expect(shell.persistedSessions.map((m) => m.id), isNot(contains(gone.id)));
    expect(
      shell.persistedSessions.map((m) => m.id),
      containsAll([keepA.id, keepB.id]),
    );
    expect(manager.sessions.map((s) => s.id), isNot(contains(gone.id)));
  });

  testWidgets('local active deletion fallback is the first fresh-order loaded '
      'row and the selected id equals the active id', (tester) async {
    final env = MemoryExecutionEnv(cwd: '/');
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final manager = FlutterSessionManager(
      env: env,
      sessionsRoot: '/sessions',
      repo: repo,
      includeSharedSessionRoots: false,
    );
    final services = <AgentService>[];
    addTearDown(() async {
      manager.dispose();
      for (final service in services) {
        service.dispose();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
    });
    AgentService makeService() {
      final service = _service(env);
      services.add(service);
      return service;
    }

    final base = DateTime.now().millisecondsSinceEpoch - 60000;
    final older = await persist(repo, env, 'older', 'older text', base);
    final fresh = await persist(repo, env, 'fresh', 'fresh text', base + 10000);
    final gone = await persist(repo, env, 'gone', 'gone text', base + 20000);
    // Insertion order fresh -> older -> gone; after deleting gone,
    // _sessions.values.last would be older while fresh listing starts fresh.
    await manager.openSession(
      fresh,
      config: _config,
      serviceFactory: () async => makeService(),
    );
    await manager.openSession(
      older,
      config: _config,
      serviceFactory: () async => makeService(),
    );
    await manager.openSession(
      gone,
      config: _config,
      serviceFactory: () async => makeService(),
    );

    await _pumpShell(tester, manager);
    final shell = _shell(tester);
    expect(shell.selectedSessionId, gone.id);

    await manager.deleteSession(gone.id);
    await shell.reloadPersistedSessions();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(manager.activeId, fresh.id);
    expect(shell.selectedSessionId, fresh.id);
    expect(shell.selectedSessionId, manager.activeId);
    expect(find.text('fresh text'), findsWidgets);
    expect(find.text('gone text'), findsNothing);
    expect(shell.persistedSessions.map((m) => m.id), isNot(contains(gone.id)));
    expect(
      shell.persistedSessions.map((m) => m.id),
      containsAll([older.id, fresh.id]),
    );
  });

  testWidgets('a pending id no longer masks the manager active id after its '
      'row is removed, and reload drops the deleted persisted row', (
    tester,
  ) async {
    final env = MemoryExecutionEnv(cwd: '/');
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final manager = FlutterSessionManager(
      env: env,
      sessionsRoot: '/sessions',
      repo: repo,
      includeSharedSessionRoots: false,
    );
    addTearDown(() async {
      manager.dispose();
      for (final session in manager.sessions) {
        session.service.dispose();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
    });
    final activeService = _service(env)
      ..messages.add(FahChatMessage(role: 'user', content: 'live transcript'));
    manager.addSession('active-live', activeService);

    final pendingMeta = await persist(
      repo,
      env,
      'pending-row',
      'pending row',
      DateTime.now().millisecondsSinceEpoch,
    );
    await manager.listPersistedSessions();

    await _pumpShell(tester, manager);
    final shell = _shell(tester);
    expect(shell.selectedSessionId, 'active-live');

    shell.pendingOpenId = pendingMeta.id;
    await tester.pump();
    expect(shell.selectedSessionId, pendingMeta.id);

    // The row is removed while the open is still pending.
    await manager.deleteSession(pendingMeta.id);
    await shell.reloadPersistedSessions();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(shell.pendingOpenId, isNull);
    expect(shell.selectedSessionId, 'active-live');
    expect(shell.selectedSessionId, manager.activeId);
    expect(
      shell.persistedSessions.map((m) => m.id),
      isNot(contains(pendingMeta.id)),
    );

    // Even a manually-set absent pending id can never pin the selection.
    shell.pendingOpenId = 'ghost-absent';
    await tester.pump();
    expect(shell.selectedSessionId, 'active-live');
    expect(find.byKey(const ValueKey('sessionOpeningIndicator')), findsNothing);
    shell.pendingOpenId = null;
    await tester.pump();
  });
}
