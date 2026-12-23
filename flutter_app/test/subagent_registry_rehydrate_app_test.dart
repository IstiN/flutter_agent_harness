/// Issue #488 AC2 on the APP host: the subagent registry is persisted into
/// the parent session and rehydrated when that session is loaded — a
/// reloaded/restarted app must still address its children in
/// task_send / task_resume / task_status instead of answering
/// "no subagent with id". Children whose transcript exists on disk are
/// adopted even without a registry snapshot row.
library;

import 'package:fa/services/agent_service.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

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

void main() {
  test(
    'a child transcript on disk is adopted when its parent session loads',
    () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final service = await AgentService.create(
        config: AgentConfig(
          providerKind: 'openai-completions',
          modelId: 'test-model',
          baseUrl: 'https://example.test',
          apiKey: 'sk-test',
        ),
        env: env,
        streamFunction: _singleTextResponse('ok'),
        sessionsRoot: '/sessions',
      );
      addTearDown(service.dispose);
      await service.initialize();

      final parent = await service.repo.create(
        const JsonlSessionCreateOptions(
          cwd: '/work',
          id: 'parent-1',
          metadata: {'agent': 'fa', 'model': 'test-model'},
        ),
      );
      final parentMeta = await parent.getMetadata();
      // The child's header links it back to the parent (agent: subagent,
      // parent: <parent id>, id: <child id>) — the shape the app's
      // childSessionFactory writes.
      await service.repo.create(
        const JsonlSessionCreateOptions(
          cwd: '/work',
          id: 'mini-hi',
          metadata: {
            'agent': 'subagent',
            'id': 'mini-hi',
            'parent': 'parent-1',
          },
        ),
      );

      await service.loadSession(parentMeta);

      final manager = service.subagentManager!;
      expect(
        manager['mini-hi'],
        isNotNull,
        reason: 'adopted child must be addressable after the load',
      );
    },
  );

  test(
    'a persisted subagent_registry record rehydrates on session load',
    () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final service = await AgentService.create(
        config: AgentConfig(
          providerKind: 'openai-completions',
          modelId: 'test-model',
          baseUrl: 'https://example.test',
          apiKey: 'sk-test',
        ),
        env: env,
        streamFunction: _singleTextResponse('ok'),
        sessionsRoot: '/sessions',
      );
      addTearDown(service.dispose);
      await service.initialize();

      final parent = await service.repo.create(
        const JsonlSessionCreateOptions(
          cwd: '/work',
          id: 'parent-2',
          metadata: {'agent': 'fa', 'model': 'test-model'},
        ),
      );
      await parent.appendCustomEntry(
        customType: subagentRegistryRecordType,
        data: [
          {
            'id': 'worker-7',
            'sessionId': '/sessions/work/child.jsonl',
            'status': 'completed',
            'task': 'say hi',
            'createdAt': '2026-01-01T00:00:00.000Z',
          },
        ],
      );
      final parentMeta = await parent.getMetadata();

      await service.loadSession(parentMeta);

      final handle = service.subagentManager!['worker-7'];
      expect(
        handle,
        isNotNull,
        reason: 'the snapshot row must rehydrate on load',
      );
      expect(handle!.status, SubagentStatus.completed);
    },
  );
}
