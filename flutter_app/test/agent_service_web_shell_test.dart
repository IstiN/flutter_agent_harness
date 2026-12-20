// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:fa/sandbox/env_factory_io.dart'
    as app_env
    show SandboxedExecutionEnv;
import 'package:fa/sandbox/fs_persistence.dart';
import 'package:fa/sandbox/memory_shell.dart';
import 'package:fa/sandbox/persistent_web_env.dart';
import 'package:fa/services/agent_service.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('real create wires host-only shell to the live SDK cube gate', () async {
    var directCalls = 0;
    final shell = MemoryShell(
      browserWebShell: true,
      httpClient: MockClient((request) async {
        directCalls++;
        return http.Response('DIRECT MUST NOT RUN', 500);
      }),
    );
    final base = MemoryExecutionEnv(cwd: '/', shell: shell);
    shell.attach(base);
    final persistent = await PersistentWebExecutionEnv.restore(
      base,
      InMemoryFsSnapshotStore(),
      persistDelay: Duration.zero,
    );
    final sandboxed = app_env.SandboxedExecutionEnv(persistent, '');
    final cubeEnv = SandboxedExecutionEnv(sandboxed, null, workspaceRoot: '/');
    final hostTargets = <String>[];
    final hostClient = MockClient((request) async {
      expect(request.headers['X-AIN-Host-Http'], '1');
      expect(request.headers['authorization'], 'Bearer service-token');
      final payload = jsonDecode(request.body) as Map<String, Object?>;
      expect(payload['v'], 1);
      expect(payload['method'], 'GET');
      expect(payload['follow_redirects'], isFalse);
      final target = payload['url']! as String;
      hostTargets.add(target);
      var status = 200;
      var body = 'service-body';
      final headers = <String, String>{'content-type': 'text/plain'};
      if (target.endsWith('/start')) {
        status = 302;
        body = '';
        headers['location'] = 'https://revoked.example/next';
        // Revoke AFTER the allowed hop's host POST but BEFORE Fa evaluates
        // the returned Location. The next gate decision must see this spec.
        cubeEnv.updateSpec(_cubeSpec('revoked'));
      }
      return http.Response(
        jsonEncode({
          'v': 1,
          'status': status,
          'final_url': target,
          'redirects': 0,
          'content_type': 'text/plain',
          'headers': headers,
          'body': body,
          'truncated': false,
          'body_bytes': utf8.encode(body).length,
        }),
        200,
      );
    });
    final service = await AgentService.create(
      config: AgentConfig(
        providerKind: 'openai-completions',
        modelId: 'test-model',
        baseUrl: 'https://example.test',
        apiKey: 'test-key',
      ),
      env: cubeEnv,
      streamFunction: _unusedModel(),
      watchExternalSessions: false,
      sessionsRoot: '/sessions',
      configHomeDir: '/test-home',
      webSearchConfigOverride: WebSearchConfig(
        httpClient: hostClient,
        hostFetchUrl: Uri.parse('https://api.aiin.by/v1/web/fetch'),
        hostBearerToken: () => 'service-token',
      ),
    );
    addTearDown(service.dispose);

    cubeEnv.updateSpec(_cubeSpec('live', allowHost: 'example.com'));
    expect(cubeEnv.activeSpec?.name, 'live');
    var result = (await service.env.exec(
      'curl -s -o /tmp/service.html https://example.com/ok',
    )).valueOrNull!;
    expect(result.exitCode, 0, reason: result.stderr);
    expect(hostTargets, ['https://example.com/ok']);
    expect(
      (await base.readTextFile('/tmp/service.html')).valueOrNull,
      'service-body',
    );
    await persistent.flush();

    cubeEnv.updateSpec(_cubeSpec('revoked'));
    result = (await service.env.exec(
      'curl -s https://initial-denied.example/',
    )).valueOrNull!;
    expect(result.exitCode, isNonZero);
    expect(result.stderr, contains('denied'));
    expect(hostTargets, hasLength(1));

    cubeEnv.updateSpec(_cubeSpec('live', allowHost: '*'));
    result = (await service.env.exec(
      'curl -s -L -o /tmp/revoked.html https://example.com/start',
    )).valueOrNull!;
    expect(result.exitCode, isNonZero);
    expect(result.stderr, contains('denied'));
    expect(hostTargets, [
      'https://example.com/ok',
      'https://example.com/start',
    ]);
    expect((await base.readTextFile('/tmp/revoked.html')).valueOrNull, isNull);
    expect(directCalls, 0);
  });

  test('session clone preserves the host shell relay', () async {
    final shell = MemoryShell(browserWebShell: true);
    final base = MemoryExecutionEnv(cwd: '/', shell: shell);
    shell.attach(base);
    var hostCalls = 0;
    final service = await AgentService.create(
      config: AgentConfig(
        providerKind: 'openai-completions',
        modelId: 'test-model',
        baseUrl: 'https://example.test',
        apiKey: 'test',
      ),
      env: base,
      streamFunction: _unusedModel(),
      watchExternalSessions: false,
      sessionsRoot: '/sessions',
      configHomeDir: '/test-home',
      webSearchConfigOverride: WebSearchConfig(
        httpClient: MockClient((request) async {
          hostCalls++;
          return http.Response(
            jsonEncode({
              'v': 1,
              'status': 200,
              'final_url': 'https://example.com/',
              'redirects': 0,
              'content_type': 'text/plain',
              'headers': {'content-type': 'text/plain'},
              'body': 'clone-body',
              'truncated': false,
              'body_bytes': 10,
            }),
            200,
          );
        }),
        hostFetchUrl: Uri.parse('https://api.aiin.by/v1/web/fetch'),
      ),
    );
    addTearDown(service.dispose);
    final clone = service.clone();
    addTearDown(clone.dispose);

    final result = (await clone.env.exec(
      'curl -sS https://example.com/',
    )).valueOrNull!;
    expect(result.exitCode, 0, reason: result.stderr);
    expect(result.stdout, 'clone-body');
    expect(hostCalls, 1);
  });

  test('production clones rebuild session-affine stream functions', () async {
    final service = await AgentService.create(
      config: AgentConfig(
        providerKind: 'openai-completions',
        modelId: 'test-model',
        baseUrl: 'https://example.test',
        apiKey: 'test',
      ),
      env: MemoryExecutionEnv(cwd: '/'),
      watchExternalSessions: false,
      sessionsRoot: '/sessions',
      configHomeDir: '/test-home',
    );
    addTearDown(service.dispose);
    final clone = service.clone();
    addTearDown(clone.dispose);
    final grandchild = clone.clone();
    addTearDown(grandchild.dispose);

    expect(
      identical(service.agent.streamFunction, clone.agent.streamFunction),
      isFalse,
    );
    expect(
      identical(clone.agent.streamFunction, grandchild.agent.streamFunction),
      isFalse,
    );
  });

  test(
    'parallel cloned sessions keep tool results in their own transcripts',
    () async {
      final shell = MemoryShell(browserWebShell: true);
      final base = MemoryExecutionEnv(cwd: '/', shell: shell);
      shell.attach(base);
      final service = await AgentService.create(
        config: AgentConfig(
          providerKind: 'openai-completions',
          modelId: 'test-model',
          baseUrl: 'https://example.test',
          apiKey: 'test',
        ),
        env: base,
        streamFunction: _parallelToolRouter,
        watchExternalSessions: false,
        sessionsRoot: '/sessions',
        configHomeDir: '/test-home',
        webSearchConfigOverride: WebSearchConfig(
          httpClient: MockClient(
            (request) async => http.Response(
              jsonEncode({
                'v': 1,
                'status': 200,
                'final_url': 'https://example.com/',
                'redirects': 0,
                'content_type': 'text/plain',
                'headers': {'content-type': 'text/plain'},
                'body': '',
                'truncated': false,
                'body_bytes': 0,
              }),
              200,
            ),
          ),
          hostFetchUrl: Uri.parse('https://api.aiin.by/v1/web/fetch'),
        ),
      );
      addTearDown(service.dispose);
      final clone = service.clone();
      addTearDown(clone.dispose);
      await clone.initialize();
      expect(
        identical(service.agent.streamFunction, clone.agent.streamFunction),
        isTrue,
      );
      service.approval.mode = ApprovalMode.yolo;
      clone.approval.mode = ApprovalMode.yolo;

      await Future.wait([
        service.sendText('PARALLEL_A'),
        clone.sendText('PARALLEL_B'),
      ]);
      await Future.wait([service.waitForIdle(), clone.waitForIdle()]);

      final aResults = service.agent.state.messages
          .whereType<ToolResultMessage>()
          .map((m) => m.toolCallId)
          .toList();
      final bResults = clone.agent.state.messages
          .whereType<ToolResultMessage>()
          .map((m) => m.toolCallId)
          .toList();
      expect(aResults, ['call-a']);
      expect(bResults, ['call-b']);
      expect(service.agent.state.messages.whereType<UserMessage>().length, 1);
      expect(clone.agent.state.messages.whereType<UserMessage>().length, 1);
    },
  );
}

CubeSpec _cubeSpec(String name, {String? allowHost}) => CubeSpec(
  name: name,
  tools: const CubeToolPolicy(allow: {'curl'}),
  filesystem: const CubeFsPolicy(workspace: '/'),
  network: CubeNetworkPolicy(
    allow: [if (allowHost != null) CubeNetworkRule(host: allowHost)],
  ),
);

StreamFunction _unusedModel() => (model, context, {cancelToken}) {
  final stream = AssistantMessageEventStream();
  stream.end();
  return stream;
};

const _parallelModel = Model(
  id: 'test-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: 100000,
  maxTokens: 4096,
);

AssistantMessage _parallelAssistant(String text, StopReason reason) =>
    AssistantMessage(
      content: [TextContent(text: text)],
      api: _parallelModel.api,
      provider: _parallelModel.provider,
      model: _parallelModel.id,
      usage: Usage.zero,
      stopReason: reason,
      timestamp: DateTime.now(),
    );

List<AssistantMessageEvent> _parallelTextEvents(String text) {
  final partial = _parallelAssistant(text, StopReason.stop);
  return [
    StartEvent(partial: _parallelAssistant('', StopReason.stop)),
    TextDeltaEvent(contentIndex: 0, delta: text, partial: partial),
    DoneEvent(reason: StopReason.stop, message: partial),
  ];
}

StreamFunction _parallelToolRouter = (model, context, {cancelToken}) {
  final stream = AssistantMessageEventStream();
  final last = context.messages.last;
  if (last is ToolResultMessage) {
    for (final event in _parallelTextEvents(
      last.toolCallId == 'call-a' ? 'A_OK' : 'B_OK',
    )) {
      stream.push(event);
    }
    stream.end();
    return stream;
  }
  final userText = context.messages
      .whereType<UserMessage>()
      .expand(
        (m) => m.content is List<ContentBlock>
            ? m.content as List<ContentBlock>
            : [TextContent(text: '${m.content}')],
      )
      .whereType<TextContent>()
      .map((b) => b.text)
      .join('\n');
  final isA = userText.contains('PARALLEL_A');
  final call = ToolCall(
    id: isA ? 'call-a' : 'call-b',
    name: 'bash',
    arguments: {'command': 'curl -s https://example.com/${isA ? 'a' : 'b'}'},
  );
  final empty = _parallelAssistant('', StopReason.stop);
  final partial = AssistantMessage(
    content: [call],
    api: _parallelModel.api,
    provider: _parallelModel.provider,
    model: _parallelModel.id,
    usage: Usage.zero,
    stopReason: StopReason.toolUse,
    timestamp: DateTime.now(),
  );
  stream.push(StartEvent(partial: empty));
  stream.push(ToolCallStartEvent(contentIndex: 0, partial: empty));
  stream.push(
    ToolCallEndEvent(contentIndex: 0, toolCall: call, partial: partial),
  );
  stream.push(DoneEvent(reason: StopReason.toolUse, message: partial));
  stream.end();
  return stream;
};
