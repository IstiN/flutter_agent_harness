// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/voice_chat_subagent.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

StreamFunction _textStream(String text, {List<Model>? seen}) {
  return (model, context, {cancelToken}) {
    seen?.add(model);
    final stream = AssistantMessageEventStream();
    stream.push(
      DoneEvent(
        reason: StopReason.stop,
        message: AssistantMessage(
          content: [TextContent(text: text)],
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
}

Agent _agent(StreamFunction fn) => Agent(
  model: Model(
    id: 'main-model',
    api: 'test',
    provider: 'test',
    baseUrl: 'https://example.com/v1',
    contextWindow: 100000,
    maxTokens: 4096,
  ),
  systemPrompt: 'test',
  streamFunction: fn,
  toolRegistry: ToolRegistry(const []),
);

void main() {
  test('voice subagent runs on the voice routing role model', () async {
    final voiceModels = <Model>[];
    final taskModels = TaskModelsStore.inMemory({
      TaskRole.voice: const TaskRoleConfig(
        providerKind: 'openai-completions',
        baseUrl: 'https://voice.example/v1',
        modelId: 'voice-1',
        keyless: true,
      ),
    });
    final service = AgentService(
      agent: _agent(_textStream('main')),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
      taskModelsStore: taskModels,
      rolesStreamFactory: (kind, key) =>
          _textStream('voice reply', seen: voiceModels),
    );
    final sub = VoiceChatSubagent(service: service);
    expect(sub.agent.state.model.id, 'voice-1');
    sub.steerUserText('hello');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(voiceModels.single.id, 'voice-1');
    expect(sub.agent.state.messages.last, isA<AssistantMessage>());
    sub.dispose();
  });

  test('send_to_main_agent forwards a task to the main chat agent', () async {
    final mainMessages = <Message>[];
    final service = AgentService(
      agent: _agent((model, context, {cancelToken}) {
        mainMessages.addAll(context.messages);
        return _textStream('main done')(
          model,
          context,
          cancelToken: cancelToken,
        );
      }),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
    final sub = VoiceChatSubagent(service: service);
    final tool = sub.agent.state.tools.whereType<AgentTool>().singleWhere(
      (tool) => tool.name == 'send_to_main_agent',
    );
    final result = await tool.execute({'message': 'run the tests'}, null, null);
    expect(
      result.content.whereType<TextContent>().single.text,
      contains('Sent'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final delivered =
        mainMessages.whereType<UserMessage>().single.content as String;
    expect(delivered, startsWith('from voice (agent message'));
    expect(delivered, contains('agent_message'));
    expect(delivered, contains('to: "voice"'));
    sub.dispose();
  });

  test('voice system prompt carries compact main-session context', () async {
    final main = _agent(_textStream('main'));
    main.state.messages = [UserMessage.text('работаем над проектом VoiceBox')];
    final service = AgentService(
      agent: main,
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
    final sub = VoiceChatSubagent(service: service);
    expect(
      sub.agent.state.systemPrompt,
      contains('Current main-session context'),
    );
    expect(sub.agent.state.systemPrompt, contains('VoiceBox'));
    sub.dispose();
  });

  test('voice transcript is bounded to recent turns', () async {
    final service = AgentService(
      agent: _agent(_textStream('main')),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
    final sub = VoiceChatSubagent(service: service);
    final messages = [
      for (var i = 0; i < VoiceChatSubagent.maxHistoryMessages + 10; i++)
        UserMessage.text('turn $i'),
    ];
    final trimmed = await sub.agent.transformContext!(messages, null);
    expect(
      trimmed.length,
      lessThanOrEqualTo(VoiceChatSubagent.maxHistoryMessages),
    );
    expect((trimmed.first as UserMessage).content, startsWith('turn '));
    sub.dispose();
  });
  test(
    'a voice-router pick made during a call applies on the next turn',
    () async {
      final voiceModels = <Model>[];
      final taskModels = TaskModelsStore.inMemory();
      final service = AgentService(
        agent: _agent(_textStream('main')),
        env: MemoryExecutionEnv(),
        sessionsRoot: '/sessions',
        taskModelsStore: taskModels,
        rolesStreamFactory: (kind, key) =>
            _textStream('voice reply', seen: voiceModels),
      );
      final sub = VoiceChatSubagent(service: service);
      expect(sub.agent.state.model.id, 'main-model');
      await taskModels.setOverride(
        TaskRole.voice,
        const TaskRoleConfig(
          providerKind: 'openai-completions',
          baseUrl: 'http://127.0.0.1:8000/v1',
          modelId: 'ukisai/Swift-Qwen4-35B-A3B-MLX-4bit',
          keyless: true,
        ),
      );
      sub.steerUserText('hello');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(sub.agent.state.model.id, 'ukisai/Swift-Qwen4-35B-A3B-MLX-4bit');
      expect(voiceModels.single.id, 'ukisai/Swift-Qwen4-35B-A3B-MLX-4bit');
      sub.dispose();
    },
  );

  test('unconfigured voice role falls back to the current main model', () {
    final service = AgentService(
      agent: _agent(_textStream('main')),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
    final sub = VoiceChatSubagent(service: service);
    expect(sub.agent.state.model.id, 'main-model');
    sub.dispose();
  });
}
