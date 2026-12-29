import 'dart:async';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

Future<AgentViewModel> _waitFor(
  AgentRuntimeClient client,
  bool Function(AgentViewModel view) predicate, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  if (predicate(client.view)) return client.view;
  return client.views.firstWhere(predicate).timeout(timeout);
}

void _sharedSuite(String label, Future<AgentRuntimeClient> Function(Map<String, Object?> config) start) {
  group(label, () {
    test('ping reports the runtime', () async {
      final client = await start({});
      addTearDown(client.close);
      final pong = await client.ping();
      expect(pong['ok'], isTrue);
      expect(pong['protocol'], runtimeProtocolVersion);
    });

    test('prompt projects a prepared transcript', () async {
      final client = await start({
        'coalesceMs': 16,
        'turns': [
          {'text': 'Hello there'},
        ],
      });
      addTearDown(client.close);
      final result = await client.prompt('hi');
      expect(result['accepted'], 'prompt');
      final view = await _waitFor(
        client,
        (view) =>
            !view.running &&
            view.items.any(
              (item) =>
                  item.role == AgentViewRole.assistant &&
                  item.text == 'Hello there',
            ),
      );
      final user = view.items.firstWhere(
        (item) => item.role == AgentViewRole.user,
      );
      expect(user.text, 'hi');
      expect(
        view.items.where((item) => item.role == AgentViewRole.user),
        hasLength(1),
      );
      expect(user.timestampLabel, matches(RegExp(r'^\d\d:\d\d$')));
      final assistant = view.items.firstWhere(
        (item) => item.role == AgentViewRole.assistant,
      );
      expect(assistant.status, AgentViewStatus.done);
      expect(assistant.statusBadge, 'Done');
      expect(view.statusLabel, 'Idle');
    });

    test('tool calls get a prepared one-line summary and badge', () async {
      final client = await start({
        'turns': [
          {
            'tool': {
              'id': 'call-1',
              'name': 'echo',
              'args': {'text': 'tool says hi'},
            },
          },
          {'text': 'done with tool'},
        ],
      });
      addTearDown(client.close);
      await client.prompt('use a tool');
      final view = await _waitFor(
        client,
        (view) =>
            !view.running &&
            view.items.any(
              (item) =>
                  item.role == AgentViewRole.assistant &&
                  item.text == 'done with tool',
            ),
      );
      final tool = view.items.firstWhere(
        (item) => item.role == AgentViewRole.tool,
      );
      expect(tool.toolName, 'echo');
      expect(tool.toolSummary, 'echo text=tool says hi');
      expect(tool.statusBadge, 'Done');
      expect(tool.detail, 'tool says hi');
      expect(view.activeTool, isNull);
    });

    test('streaming tokens are coalesced into few view emissions', () async {
      final chunks = [for (var i = 0; i < 40; i++) 'tok$i '];
      final client = await start({
        'coalesceMs': 32,
        'turns': [
          {'text': chunks.join(), 'chunks': chunks, 'delayMs': 2},
        ],
      });
      addTearDown(client.close);
      await client.prompt('stream');
      final view = await _waitFor(
        client,
        (view) =>
            !view.running &&
            view.items.any(
              (item) =>
                  item.role == AgentViewRole.assistant &&
                  item.text == chunks.join(),
            ),
      );
      expect(view.items.where((i) => i.role == AgentViewRole.assistant), hasLength(1));
      // 40 token deltas plus lifecycle events collapse into far fewer
      // prepared view emissions (one per ~32 ms window).
      expect(client.viewEvents, lessThan(chunks.length));
      expect(client.viewEvents, greaterThan(0));
    });

    test('sessions can be created and switched', () async {
      final client = await start({
        'turns': [
          {'text': 'first session'},
          {'text': 'second session'},
        ],
      });
      addTearDown(client.close);
      await client.prompt('one');
      final second = await client.newSession();
      expect(second, isNot('main'));
      var view = await client.snapshot();
      expect(view.sessionId, second);
      expect(view.items, isEmpty);
      await client.prompt('two');
      view = await _waitFor(
        client,
        (view) => view.items.any((item) => item.text == 'second session'),
      );
      expect(view.sessionIds, containsAll(['main', second]));
      await client.switchSession('main');
      view = await client.snapshot();
      expect(view.sessionId, 'main');
      expect(view.items.any((item) => item.text == 'first session'), isTrue);
      expect(view.items.any((item) => item.text == 'second session'), isFalse);
    });

    test('steer during a run reaches the agent', () async {
      final client = await start({
        'turns': [
          {
            'text': 'slow answer',
            'chunks': ['slow ', 'answer'],
            'delayMs': 150,
          },
          {'text': 'after steering'},
        ],
      });
      addTearDown(client.close);
      final run = client.prompt('start');
      await _waitFor(client, (view) => view.running);
      final steered = await client.steer('also this');
      expect(steered['accepted'], 'steer');
      await run;
      final view = await _waitFor(
        client,
        (view) =>
            !view.running &&
            view.items.any(
              (item) =>
                  item.role == AgentViewRole.user && item.text == 'also this',
            ),
      );
      expect(view.items.any((item) => item.text == 'after steering'), isTrue);
    });

    test('cancel stops a streaming run', () async {
      final client = await start({
        'turns': [
          {
            'text': 'never finished',
            'chunks': [for (var i = 0; i < 50; i++) 'x'],
            'delayMs': 100,
          },
        ],
      });
      addTearDown(client.close);
      final run = client.prompt('start');
      await _waitFor(client, (view) => view.streaming);
      await client.cancel();
      await run.timeout(const Duration(seconds: 10));
      final view = await _waitFor(client, (view) => !view.running);
      expect(view.running, isFalse);
    });

    test('drive status badge is projected', () async {
      final client = await start({});
      addTearDown(client.close);
      await client.setDriveStatus(
        const AgentDriveStatusView(
          state: 'syncing',
          label: 'Syncing Drive',
          pendingCount: 2,
        ),
      );
      final view = await _waitFor(
        client,
        (view) => view.driveStatus?.state == 'syncing',
      );
      expect(view.driveStatus!.label, 'Syncing Drive');
      expect(view.driveStatus!.pendingCount, 2);
    });
  });
}

void main() {
  _sharedSuite('inline transport', (config) async => startInlineAgentClient(config: config));

  _sharedSuite('native isolate transport', (config) async {
    final client = await startNativeAgentClient(config: config);
    expect(client, isNotNull, reason: 'isolate worker must start');
    return client!;
  });

  test('deferred approval is shown in the view and resolved by approve', () async {
    final client = startInlineAgentClient(
      config: {
        'approvalTools': ['echo'],
        'turns': [
          {
            'tool': {
              'id': 'call-a',
              'name': 'echo',
              'args': {'text': 'approved text'},
            },
          },
          {'text': 'finished'},
        ],
      },
      hostHandler: (call) async => RuntimeHostResult.ok(
        id: call.id,
        result: const {'deferred': true},
      ),
    );
    addTearDown(client.close);
    final run = client.prompt('needs approval');
    final waiting = await _waitFor(
      client,
      (view) => view.pendingInteractions.isNotEmpty,
    );
    final pending = waiting.pendingInteractions.single;
    expect(pending.kind, 'approval');
    expect(pending.title, 'Allow echo?');
    expect(waiting.statusLabel, 'Waiting for approval');
    await client.approve(pending.id, approved: true);
    await run;
    final view = await _waitFor(
      client,
      (view) =>
          !view.running && view.items.any((item) => item.text == 'finished'),
    );
    expect(view.pendingInteractions, isEmpty);
    final tool = view.items.firstWhere((item) => item.role == AgentViewRole.tool);
    expect(tool.detail, 'approved text');
  });

  test('host-answered approval does not need a client command', () async {
    final client = startInlineAgentClient(
      config: {
        'approvalTools': ['echo'],
        'turns': [
          {
            'tool': {
              'id': 'call-b',
              'name': 'echo',
              'args': {'text': 'denied text'},
            },
          },
          {'text': 'after denial'},
        ],
      },
      hostHandler: (call) async => RuntimeHostResult.ok(
        id: call.id,
        result: const {'approved': false},
      ),
    );
    addTearDown(client.close);
    await client.prompt('deny me');
    final view = await _waitFor(
      client,
      (view) =>
          !view.running &&
          view.items.any((item) => item.text == 'after denial'),
    );
    final tool = view.items.firstWhere((item) => item.role == AgentViewRole.tool);
    expect(tool.detail, contains('denied'));
  });

  test('plugin tools are executed by the host over RPC', () async {
    final seen = <String>[];
    final client = startInlineAgentClient(
      config: {
        'pluginTools': ['calendar'],
        'turns': [
          {
            'tool': {
              'id': 'call-c',
              'name': 'calendar',
              'args': {'day': 'today'},
            },
          },
          {'text': 'calendar done'},
        ],
      },
      hostHandler: (call) async {
        seen.add('${call.service.name}.${call.method}:${call.args['tool']}');
        return RuntimeHostResult.ok(
          id: call.id,
          result: const {'text': '2 events'},
        );
      },
    );
    addTearDown(client.close);
    await client.prompt('calendar?');
    final view = await _waitFor(
      client,
      (view) =>
          !view.running &&
          view.items.any((item) => item.text == 'calendar done'),
    );
    expect(seen, ['pluginTool.execute:calendar']);
    final tool = view.items.firstWhere((item) => item.role == AgentViewRole.tool);
    expect(tool.detail, '2 events');
  });

  test('runtime-owned sandbox shell runs commands', () async {
    final env = LocalExecutionEnv(cwd: Directory.systemTemp.path);
    late final AgentWorkerRuntime runtime;
    final transport = InlineTransport(
      onRequest: (request) => runtime.handle(request),
    );
    runtime = AgentWorkerRuntime(
      emit: transport.emit,
      env: env,
      config: const {},
    );
    final client = AgentRuntimeClient(transport: transport);
    addTearDown(client.close);
    final ping = await client.ping();
    expect(ping['ownsSandbox'], isTrue);
    final result = await client.shell('echo sandbox-ok');
    expect('${result['stdout']}', contains('sandbox-ok'));
  });

  test('view deltas round-trip and rebuild the snapshot', () {
    final projector = AgentViewProjector(sessionId: 'main');
    final first = projector.build();
    projector.applyEvent(
      MessageEndEvent(UserMessage.text('hello', timestamp: DateTime.utc(2026))),
    );
    final second = projector.build();
    final delta = AgentViewDelta.between(first, second);
    final decoded = AgentViewDelta.fromMap(delta.toMap());
    final rebuilt = decoded.apply(AgentViewModel.fromMap(first.toMap()));
    expect(rebuilt.revision, second.revision);
    expect(rebuilt.items, second.items);
    expect(rebuilt.items.single.text, 'hello');
    expect(
      () => decoded.apply(second),
      throwsStateError,
    );
    final roundTrip = AgentViewModel.fromMap(second.toMap());
    expect(roundTrip.items, second.items);
    expect(roundTrip.statusLabel, second.statusLabel);
  });

  test('coalescer emits once per window with the latest state', () async {
    var builds = 0;
    final emitted = <int>[];
    late final AgentViewProjector projector;
    projector = AgentViewProjector(sessionId: 'main');
    final coalescer = AgentViewCoalescer(
      build: () {
        builds++;
        return projector.build();
      },
      emit: (next, previous) => emitted.add(next.revision),
      window: const Duration(milliseconds: 30),
    );
    for (var i = 0; i < 10; i++) {
      coalescer.schedule();
    }
    expect(emitted, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(emitted, hasLength(1));
    expect(builds, 1);
    coalescer.schedule();
    coalescer.flush();
    expect(emitted, hasLength(2));
    coalescer.close();
  });

  test('pluginTools respect read tier and YOLO approvalMode propagation stops repeat prompts', () async {
    var approvalPrompts = 0;
    final runtime = AgentWorkerRuntime(
      emit: (_) {},
      callHost: (call) async {
        if (call.service == RuntimeHostService.interaction &&
            call.method == hostApprovalMethod) {
          approvalPrompts++;
          return RuntimeHostResult.ok(
            id: call.id,
            result: {
              'approved': true,
              'decision': 'approveOnce',
              'approvalMode': 'yolo',
            },
          );
        }
        if (call.service == RuntimeHostService.pluginTool) {
          return RuntimeHostResult.ok(
            id: call.id,
            result: {'text': 'ran ${call.args['tool']}'},
          );
        }
        return RuntimeHostResult.ok(id: call.id, result: const {});
      },
      config: {
        'approvalMode': 'write',
        'pluginTools': [
          {'name': 'others', 'tier': 'read'},
          {'name': 'danger_exec', 'tier': 'exec'},
        ],
        'turns': [
          {'tool': {'id': 't1', 'name': 'others', 'args': {'tool_name': 'agent_message'}}},
          {'tool': {'id': 't2', 'name': 'danger_exec', 'args': {}}},
          {'tool': {'id': 't3', 'name': 'danger_exec', 'args': {}}},
          {'text': 'all done'},
        ],
      },
    );

    final res = await runtime.handle(
      const RuntimeRequest(
        id: 1,
        method: agentPromptMethod,
        params: {'text': 'run tools'},
      ),
    );
    expect(res.isOk, isTrue);
    // 'others' (read-tier) never prompts in write mode; first 'danger_exec'
    // prompts once and propagates approvalMode='yolo', so the second
    // 'danger_exec' runs without prompting again.
    expect(approvalPrompts, 1);
    runtime.close();
  });

  test('prompt returns newMessages and configure(history) seeds prior session messages', () async {
    final runtime = AgentWorkerRuntime(
      emit: (_) {},
      config: const {
        'persistSessions': false,
        'turns': [
          {'text': 'second reply'},
        ],
      },
    );

    final priorUser = UserMessage.text('earlier question');
    final priorAssistant = AssistantMessage(
      content: const [TextContent(text: 'earlier answer')],
      api: 'openai-completions',
      provider: 'test',
      model: 'test-model',
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.utc(2026, 12, 28, 9, 0),
    );
    final cfgRes = await runtime.handle(
      RuntimeRequest(
        id: 1,
        method: agentConfigureMethod,
        params: {
          'history': [priorUser.toJson(), priorAssistant.toJson()],
        },
      ),
    );
    expect(cfgRes.isOk, isTrue);

    final promptRes = await runtime.handle(
      const RuntimeRequest(
        id: 2,
        method: agentPromptMethod,
        params: {'text': 'follow up'},
      ),
    );
    expect(promptRes.isOk, isTrue);
    final rawNew = promptRes.result['newMessages'] as List<Object?>;
    final decoded = [
      for (final m in rawNew)
        messageFromJson((m! as Map).cast<String, dynamic>()),
    ];
    expect(decoded, hasLength(2));
    expect(decoded.first, isA<UserMessage>());
    expect(decoded.last, isA<AssistantMessage>());

    final view = AgentViewModel.fromMap(
      (promptRes.result['view']! as Map).cast<String, Object?>(),
    );
    expect(view.items.map((i) => i.text).toList(), [
      'earlier question',
      'earlier answer',
      'follow up',
      'second reply',
    ]);
    runtime.close();
  });
}
