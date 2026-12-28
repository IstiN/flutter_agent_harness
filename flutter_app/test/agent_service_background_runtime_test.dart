import 'dart:async';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/agent_service_background_runtime.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Transport implements RuntimeTransport {
  final requests = <RuntimeRequest>[];
  final _events = StreamController<RuntimeEvent>.broadcast();
  final _done = Completer<void>();
  Map<String, Object?> response = {};
  bool fail = false;

  @override
  Future<RuntimeResponse> send(RuntimeRequest request) async {
    requests.add(request);
    if (fail && request.method == 'agent.prompt') {
      return RuntimeResponse.failure(
        id: request.id,
        error: const RuntimeError(code: 'failed', message: 'worker failed'),
      );
    }
    return RuntimeResponse.ok(id: request.id, result: response);
  }

  @override
  Stream<RuntimeEvent> get events => _events.stream;

  @override
  set hostHandler(
    Future<RuntimeHostResult> Function(RuntimeHostCall call)? handler,
  ) {}

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> close() async {
    if (!_done.isCompleted) _done.complete();
    await _events.close();
  }
}

AgentService _service() => AgentService(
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
    streamFunction: (Model model, dynamic context, {cancelToken}) =>
        throw UnimplementedError(),
    toolRegistry: ToolRegistry(const []),
  ),
  env: MemoryExecutionEnv(),
  sessionsRoot: '/sessions',
  config: AgentConfig(
    providerKind: 'test',
    modelId: 'test-model',
    baseUrl: 'https://example.com',
    apiKey: 'test-key',
  ),
);

AgentTranscriptItem _item(String id, AgentViewRole role, String text) =>
    AgentTranscriptItem(
      id: id,
      role: role,
      text: text,
      status: AgentViewStatus.done,
      statusBadge: '',
      timestampMs: 0,
      timestampLabel: '',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AgentService service;
  late _Transport transport;
  late AgentRuntimeClient client;

  setUp(() {
    service = _service();
    transport = _Transport();
    client = AgentRuntimeClient(transport: transport);
    service.backgroundAgentRuntime = client;
  });

  tearDown(() async {
    await service.disposeBackgroundRuntime();
    service.dispose();
  });

  test(
    'main background turn keeps valid messages and skips invalid ones',
    () async {
      final before = service.agent.state.messages.length;
      transport.response = {
        'newMessages': [
          UserMessage.text('from worker').toJson(),
          'not a message',
          <String, Object?>{'role': 'unknown-role'},
        ],
      };
      await service.sendThroughBackgroundRuntime(client, 'hello');
      expect(transport.requests.single.method, 'agent.prompt');
      expect(transport.requests.single.params['text'], 'hello');
      expect(service.agent.state.messages.length, before + 1);
      expect(service.isStreaming, isFalse);
    },
  );

  test('empty background turns and steering do not add messages', () async {
    final before = service.agent.state.messages.length;
    await service.sendThroughBackgroundRuntime(client, 'empty');
    transport.response = {'newMessages': <Object?>[]};
    await service.sendThroughBackgroundRuntime(client, 'empty list');
    transport.response = {
      'newMessages': [42],
    };
    await service.sendThroughBackgroundRuntime(client, 'invalid');

    await service.sendThroughBackgroundRuntime(client, 'steer', steer: true);
    expect(transport.requests.last.method, 'agent.steer');

    transport.response = {
      'newMessages': [UserMessage.text('child').toJson()],
    };
    await service.sendThroughBackgroundRuntime(
      client,
      'child',
      sessionId: 'child',
      steer: true,
    );
    expect(transport.requests.last.method, 'agent.prompt');
    expect(transport.requests.last.params['sessionId'], 'child');
    expect(service.agent.state.messages.length, before);
  });

  test(
    'background turn failure is reported only by the active client',
    () async {
      transport.fail = true;
      await service.sendThroughBackgroundRuntime(client, 'fail');
      expect(service.error, contains('Background agent failed'));
      expect(service.isStreaming, isFalse);

      service.error = null;
      service.backgroundAgentRuntime = null;
      await service.sendThroughBackgroundRuntime(client, 'stale');
      expect(service.error, isNull);
      service.backgroundAgentRuntime = client;
    },
  );

  test('voice turn returns the latest assistant reply', () async {
    expect(await service.runVoiceTurnInBackgroundRuntime('none'), isNull);
    transport.response = {
      'view': AgentViewModel(
        revision: 1,
        sessionId: 'voice',
        items: [
          _item('1', AgentViewRole.assistant, 'first'),
          _item('2', AgentViewRole.assistant, 'second'),
          _item('3', AgentViewRole.user, 'later user'),
        ],
        running: false,
        streaming: false,
        statusLabel: 'Idle',
      ).toMap(),
    };
    expect(await service.runVoiceTurnInBackgroundRuntime('hi'), 'second');
    expect(transport.requests.last.params['sessionId'], 'voice');

    transport.response = {'view': AgentViewModel.empty().toMap()};
    expect(await service.runVoiceTurnInBackgroundRuntime('empty'), isNull);
    service.backgroundAgentRuntime = null;
    expect(await service.runVoiceTurnInBackgroundRuntime('offline'), isNull);
    service.backgroundAgentRuntime = client;
  });

  Future<RuntimeHostResult> call(
    RuntimeHostService target,
    String method, [
    Map<String, Object?> args = const {},
  ]) => service.handleBackgroundHostCallForTest(
    RuntimeHostCall(id: 7, service: target, method: method, args: args),
  );

  test(
    'host approvals cover automatic, missing, and prompted decisions',
    () async {
      service.approval.mode = ApprovalMode.yolo;
      var result = await call(RuntimeHostService.interaction, 'approval', {
        'toolName': 'bash',
      });
      expect(result.result['approved'], isTrue);

      service.approval.mode = ApprovalMode.alwaysAsk;
      service.approval.prompt = null;
      result = await call(RuntimeHostService.interaction, 'approval');
      expect(result.result['approved'], isFalse);

      final requests = <ApprovalRequest>[];
      var decision = ApprovalDecision.deny;
      service.approval.prompt = (request) {
        requests.add(request);
        return decision;
      };
      result = await call(RuntimeHostService.interaction, 'approval', {
        'title': 'read file',
        'tier': 'read',
        'arguments': <String, Object?>{'path': '/a'},
        'body': 'needed',
      });
      expect(result.result['approved'], isFalse);
      expect(requests.last.toolName, 'read file');
      expect(requests.last.tier, ApprovalTier.read);
      expect(requests.last.arguments, {'path': '/a'});
      expect(requests.last.reason, 'needed');

      decision = ApprovalDecision.approveAlways;
      result = await call(RuntimeHostService.interaction, 'approval', {
        'toolName': 'write',
        'tier': 'unknown',
      });
      expect(result.result['approved'], isTrue);
      expect(requests.last.tier, ApprovalTier.exec);
      expect(service.approval.alwaysAllowedTools, contains('write'));

      service.approval.prompt = (_) {
        service.approval.mode = ApprovalMode.write;
        return ApprovalDecision.approveOnce;
      };
      result = await call(RuntimeHostService.interaction, 'approval');
      expect(result.result['approvalMode'], 'write');

      result = await call(RuntimeHostService.interaction, 'ask');
      expect(result.result['deferred'], isTrue);
    },
  );

  test(
    'host dispatches token, tools, files, and unsupported Drive calls',
    () async {
      final token = await call(RuntimeHostService.token, 'get');
      expect(token.result.containsKey('token'), isTrue);

      final drive = await call(RuntimeHostService.driveProvider, 'get');
      expect(drive.isOk, isFalse);
      expect(drive.error!.code, 'unsupported');

      service.agent.toolExecutor = (tool, cancelToken, onUpdate) async =>
          ToolExecutionResult.text('ran ${tool.name}');
      for (final name in ['agent_message', 'others', 'missing']) {
        final result = await call(RuntimeHostService.pluginTool, 'execute', {
          'tool': name,
          'args': <String, Object?>{'to': 'peer', 'message': 'hello'},
        });
        expect(result.isOk, isTrue);
        expect(result.result['text'], 'ran $name');
      }

      final exec = await call(RuntimeHostService.fileEnv, 'exec', {
        'command': 'echo hello',
      });
      expect(exec.id, 7);
      final unknown = await call(RuntimeHostService.fileEnv, 'unknown');
      expect(unknown.id, 7);
    },
  );
}
