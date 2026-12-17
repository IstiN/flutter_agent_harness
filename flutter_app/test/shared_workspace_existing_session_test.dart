import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/project_mount_env.dart';
import 'package:fa/services/project_mount_flow.dart';
import 'package:fa/services/session_workspace_policy.dart';
import 'package:fa/ui/apps/files_presentation_panel.dart';
import 'package:fa/ui/screens/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final _config = AgentConfig(
  providerKind: 'test',
  modelId: 'test-model',
  baseUrl: 'https://example.com',
  apiKey: '',
);

StreamFunction _okStream() => (model, context, {cancelToken}) {
  final stream = AssistantMessageEventStream();
  stream.push(
    DoneEvent(
      reason: StopReason.stop,
      message: AssistantMessage(
        content: const [TextContent(text: 'ok')],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: DateTime.now(),
      ),
    ),
  );
  stream.end();
  return stream;
};

AgentService _service(ExecutionEnv env, {bool sharedWorkspace = false}) =>
    AgentService(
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
        streamFunction: _okStream(),
        toolRegistry: ToolRegistry(const []),
      ),
      env: env,
      sessionsRoot: '/sessions',
      config: _config,
      workspacePolicy: SessionWorkspacePolicy(sharedWorkspace: sharedWorkspace),
      watchExternalSessions: false,
    );

Future<SessionMetadata> _seedLegacySession(ExecutionEnv env, String id) async {
  final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
  final session = await repo.create(
    JsonlSessionCreateOptions(
      id: id,
      cwd: '/drive/chats/$id',
      metadata: const {'agent': 'fa', 'model': 'test-model'},
    ),
  );
  await session.appendMessage(UserMessage.text('legacy turn'));
  await env.writeFile('/drive/chats/$id/historical.txt', 'keep me');
  return session.getMetadata();
}

void main() {
  test(
    'product policy opts only sharedWorkspace products into the shared root',
    () {
      final ain = FaProductConfig.fromJson(const {
        'productId': 'aiin',
        'displayName': 'AIN',
        'featureFlags': ['sharedWorkspace'],
      });

      expect(SessionWorkspacePolicy.fromProduct(ain).sharedWorkspace, isTrue);
      expect(
        SessionWorkspacePolicy.fromProduct(
          FaProductConfig.stock,
        ).sharedWorkspace,
        isFalse,
      );
    },
  );

  test('AIN boot resume and background reload use the Drive env root without '
      'rewriting the legacy session', () async {
    final inner = MemoryExecutionEnv(cwd: '/drive');
    final env = HydratingEnv(inner: inner, sandboxRoot: '/');
    final metadata = await _seedLegacySession(env, 'legacy-boot');
    final before = (await env.readTextFile(metadata.path)).getOrThrow();
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions');
    addTearDown(manager.dispose);

    final resumed = await manager.createOrResumeSession(
      config: _config,
      createFactory: () => Future<AgentService>.error(
        StateError('the legacy session should have resumed'),
      ),
      openFactory: () async => _service(env, sharedWorkspace: true),
    );

    expect(resumed.id, metadata.id);
    expect(resumed.service.currentSessionCwd, '/drive');
    expect(resumed.service.env.sessionCwd, '/drive');
    expect(resumed.service.env, same(env));

    // Drive's remote-content reload calls loadSession on the same service.
    await resumed.service.loadSession(metadata);
    expect(resumed.service.currentSessionCwd, '/drive');

    final reopened = await JsonlSessionRepo(
      fs: env,
      sessionsRoot: '/sessions',
    ).open(metadata);
    expect((await reopened.getMetadata()).cwd, '/drive/chats/legacy-boot');
    expect((await env.readTextFile(metadata.path)).getOrThrow(), before);
    expect(
      (await env.exists(
        '/drive/chats/legacy-boot/historical.txt',
      )).getOrThrow(),
      isTrue,
    );
  });

  test('stock Fa keeps the persisted per-chat cwd', () async {
    final env = MemoryExecutionEnv(cwd: '/drive');
    final metadata = await _seedLegacySession(env, 'legacy-stock');
    final service = _service(env);
    addTearDown(service.dispose);

    await service.loadSession(metadata);

    expect(service.currentSessionCwd, '/drive/chats/legacy-stock');
    expect(service.env.sessionCwd, '/drive');
  });

  testWidgets('a cloned AIN user-open lists the shared Files root with no '
      'legacy access gate', (tester) async {
    debugDirectFolderAccess = false;
    addTearDown(() => debugDirectFolderAccess = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 900);
    addTearDown(tester.view.reset);

    final inner = MemoryExecutionEnv(cwd: '/drive');
    final env = HydratingEnv(inner: inner, sandboxRoot: '/');
    await env.writeFile('/drive/shared.txt', 'shared workspace');
    final metadata = await _seedLegacySession(env, 'legacy-open');
    final before = (await env.readTextFile(metadata.path)).getOrThrow();
    final template = _service(env, sharedWorkspace: true);
    addTearDown(template.dispose);
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions');
    addTearDown(manager.dispose);

    final opened = await manager.openSession(
      metadata,
      config: _config,
      serviceFactory: () async => template.clone(),
    );
    expect(opened.service.workspacePolicy.sharedWorkspace, isTrue);
    expect(opened.service.currentSessionCwd, '/drive');
    expect(opened.service.env.sessionCwd, '/drive');

    // The cloned agent's real read tool resolves relative paths against the
    // same shared env root, not the historical per-chat folder.
    final read = opened.service.toolsForTest.whereType<AgentTool>().singleWhere(
      (tool) => tool.name == 'read',
    );
    final toolResult = await read.execute(
      const {'path': 'shared.txt'},
      null,
      null,
    );
    expect(
      toolResult.content.whereType<TextContent>().map((b) => b.text).join(),
      contains('shared workspace'),
    );

    await tester.pumpWidget(MaterialApp(home: ChatScreen(manager: manager)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Open files'));
    await tester.pumpAndSettle();

    final panel = tester.widget<FilesAppPanel>(find.byType(FilesAppPanel));
    expect(panel.presentation.sessionFolder, '/drive');
    expect(panel.presentation.initialPath, '/drive');
    expect(find.byKey(const ValueKey('filesSessionFolderGate')), findsNothing);
    expect(
      find.byKey(const ValueKey('filesSessionFolderGateAllow')),
      findsNothing,
    );
    expect(find.text('shared.txt'), findsOneWidget);
    expect((await env.readTextFile(metadata.path)).getOrThrow(), before);
    expect(
      (await env.exists(
        '/drive/chats/legacy-open/historical.txt',
      )).getOrThrow(),
      isTrue,
    );
  });
}
