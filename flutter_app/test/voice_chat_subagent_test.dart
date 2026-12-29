// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa/sandbox/fs_persistence.dart';
import 'package:fa/sandbox/persistent_web_env.dart';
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

  test(
    'voice system prompt carries main AGENTS.md context as companion ref',
    () async {
      final service = AgentService(
        agent: _agent(_textStream('main')),
        env: MemoryExecutionEnv(),
        sessionsRoot: '/sessions',
      );
      service.promptSuffix =
          '<project_context>\n'
          '<!-- From: /repo/AGENTS.md -->\n'
          'Project rule: commit as ai.teammate.\n'
          '</project_context>\n\n'
          '<skills_index>hidden skills index</skills_index>';
      final sub = VoiceChatSubagent(service: service);
      final prompt = sub.agent.state.systemPrompt;
      expect(prompt, contains('FIRST AND FOREMOST the main agent'));
      expect(prompt, contains('companion'));
      expect(
        prompt,
        contains('Main-agent project guidance (AGENTS.md reference)'),
      );
      expect(prompt, contains('Project rule: commit as ai.teammate.'));
      expect(prompt, isNot(contains('hidden skills index')));
      sub.dispose();
    },
  );

  test(
    'voice system prompt carries playback position and /break rules',
    () async {
      final service = AgentService(
        agent: _agent(_textStream('main')),
        env: MemoryExecutionEnv(),
        sessionsRoot: '/sessions',
      );
      final sub = VoiceChatSubagent(
        service: service,
        playbackStatus: () =>
            'speaking=true; elapsed_ms=1234; current_text="Старый ответ"',
      );
      final prompt = sub.agent.state.systemPrompt;
      expect(prompt, contains('## Current playback position'));
      expect(prompt, contains('speaking=true; elapsed_ms=1234'));
      expect(prompt, contains('/break'));
      expect(prompt, contains('linking words'));
      expect(prompt, contains('[[IGNORE]]'));
      expect(prompt, contains('not addressed to you'));
      expect(prompt, contains('main session you were launched from'));
      expect(prompt, contains('<otherSessionId>/voice'));
      sub.dispose();
    },
  );

  test(
    'voice subagent exposes main tools and makes bash background-only',
    () async {
      Map<String, dynamic>? seenArgs;
      final main = Agent(
        model: Model(
          id: 'main-model',
          api: 'test',
          provider: 'test',
          baseUrl: 'https://example.com/v1',
          contextWindow: 100000,
          maxTokens: 4096,
        ),
        systemPrompt: 'test',
        streamFunction: _textStream('main'),
        toolRegistry: ToolRegistry([
          AgentTool(
            name: 'bash',
            label: 'bash',
            description: 'run a shell command',
            parameters: const {
              'type': 'object',
              'properties': {
                'command': {'type': 'string'},
                'background': {'type': 'boolean'},
              },
              'required': ['command'],
            },
            executionMode: null,
            tier: ApprovalTier.exec,
            execute: (args, cancelToken, onUpdate) async {
              seenArgs = args;
              return ToolExecutionResult.text('Started background job job-1.');
            },
          ),
        ]),
      );
      final service = AgentService(
        agent: main,
        env: MemoryExecutionEnv(),
        sessionsRoot: '/sessions',
      );
      final sub = VoiceChatSubagent(service: service);
      final names = sub.agent.state.tools.map((tool) => tool.name).toList();
      expect(names, contains('bash'));
      expect(names, contains('send_to_main_agent'));
      final bash = sub.agent.state.tools.whereType<AgentTool>().singleWhere(
        (tool) => tool.name == 'bash',
      );
      expect(bash.description, contains('VOICE MODE: background-only'));
      expect(
        (bash.parameters['properties'] as Map).containsKey('background'),
        isFalse,
      );
      final result = await bash.execute(
        {'command': 'sleep 99', 'background': false},
        null,
        null,
      );
      expect(seenArgs, {'command': 'sleep 99', 'background': true});
      expect(
        result.content.whereType<TextContent>().single.text,
        contains('Started background job'),
      );
      final prompt = sub.agent.state.systemPrompt;
      expect(prompt, contains('linking phrase'));
      expect(prompt, contains('BACKGROUND-ONLY'));
      expect(prompt, contains('Runglish'));
      sub.dispose();
    },
  );

  test(
    'system prompt lists live voice agents and blocks peer ack loops',
    () async {
      final service = AgentService(
        agent: _agent(_textStream('main')),
        env: MemoryExecutionEnv(),
        sessionsRoot: '/sessions',
      );
      final sub = VoiceChatSubagent(
        service: service,
        liveAgentsSummary: () =>
            '## Live voice agents in this call\n'
            '- "Tim" (folder "ai_kb") — speaking\n'
            'Their spoken audio reaches your transcript prefixed '
            '[voice from <name> agent].',
      );
      expect(sub.agent.state.systemPrompt, contains('folder "ai_kb"'));
      expect(
        sub.agent.state.systemPrompt,
        contains('[voice from <name> agent]'),
      );
      expect(sub.agent.state.systemPrompt, contains('[[IGNORE]]'));
      expect(sub.agent.state.systemPrompt, contains('another farewell'));
      sub.dispose();
    },
  );

  test(
    'continuation merges into the last user message and reruns it',
    () async {
      final seenUsers = <String>[];
      final service = AgentService(
        agent: _agent((model, context, {cancelToken}) {
          final users = context.messages.whereType<UserMessage>();
          if (users.isNotEmpty) {
            final last = users.last;
            final content = last.content;
            seenUsers.add(
              content is String
                  ? content
                  : (content as List)
                        .whereType<TextContent>()
                        .map((b) => b.text)
                        .join(' '),
            );
          }
          return _textStream('ok')(model, context, cancelToken: cancelToken);
        }),
        env: MemoryExecutionEnv(),
        sessionsRoot: '/sessions',
      );
      final sub = VoiceChatSubagent(service: service);
      sub.steerUserText('Скажи, что такое');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await sub.continueUserText('портянки');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(seenUsers.last, 'Скажи, что такое портянки');
      expect(sub.agent.state.messages.whereType<UserMessage>().length, 1);
      sub.dispose();
    },
  );

  test(
    'user steer aborts an in-flight request and runs the new turn first',
    () async {
      final requests = <String>[];
      final firstStarted = Completer<void>();
      var call = 0;
      final StreamFunction fn = (model, context, {cancelToken}) {
        call++;
        final users = context.messages.whereType<UserMessage>();
        final last = users.isEmpty ? '' : users.last.content.toString();
        requests.add(last);
        final stream = AssistantMessageEventStream();
        var closed = false;
        void finish(String text, StopReason reason) {
          if (closed) return;
          closed = true;
          stream.push(
            DoneEvent(
              reason: reason,
              message: AssistantMessage(
                content: text.isEmpty ? [] : [TextContent(text: text)],
                api: model.api,
                provider: model.provider,
                model: model.id,
                usage: Usage.zero,
                stopReason: reason,
                timestamp: DateTime.now(),
              ),
            ),
          );
          stream.end();
        }

        if (call == 1) {
          if (!firstStarted.isCompleted) firstStarted.complete();
          cancelToken?.onCancel.then((_) {
            finish('', StopReason.aborted);
          });
          return stream;
        }
        finish('second reply', StopReason.stop);
        return stream;
      };

      final service = AgentService(
        agent: _agent(fn),
        env: MemoryExecutionEnv(),
        sessionsRoot: '/sessions',
      );
      final sub = VoiceChatSubagent(service: service);
      sub.steerUserText('first');
      await firstStarted.future;
      expect(sub.agent.state.isStreaming, isTrue);
      sub.steerUserText('second');
      for (
        var i = 0;
        i < 60 &&
            !sub.agent.state.messages.whereType<AssistantMessage>().any(
              (m) => m.content.whereType<TextContent>().any(
                (b) => b.text.contains('second reply'),
              ),
            );
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(requests.length, greaterThanOrEqualTo(2));
      expect(requests.first, contains('first'));
      expect(requests[1], contains('second'));
      final assistantText = sub.agent.state.messages
          .whereType<AssistantMessage>()
          .expand((m) => m.content.whereType<TextContent>())
          .map((b) => b.text)
          .join(' ');
      expect(assistantText, contains('second reply'));
      sub.dispose();
    },
  );

  test(
    'voice_stream tool controls stream and prompt explains interruption',
    () async {
      final actions = <String>[];
      final service = AgentService(
        agent: _agent(_textStream('main')),
        env: MemoryExecutionEnv(),
        sessionsRoot: '/sessions',
      );
      final sub = VoiceChatSubagent(
        service: service,
        voiceStreamControl: (action) async {
          actions.add(action);
          return 'done $action';
        },
      );
      expect(sub.agent.state.systemPrompt, contains('[voice interruption]'));
      expect(sub.agent.state.systemPrompt, contains('[[IGNORE]]'));
      expect(
        sub.agent.state.systemPrompt,
        contains(
          'automatic speech-to-text transcript from the live microphone',
        ),
      );
      expect(
        sub.agent.state.systemPrompt,
        contains('host stops\n  your current audio'),
      );
      final tool = sub.agent.state.tools.whereType<AgentTool>().singleWhere(
        (tool) => tool.name == 'voice_stream',
      );
      final result = await tool.execute({'action': 'pause'}, null, null);
      expect(actions, ['pause']);
      expect(
        result.content.whereType<TextContent>().map((b) => b.text).join(),
        'done pause',
      );
      sub.dispose();
    },
  );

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

  test('voice call creates a child session and compacts it on close', () async {
    final service = AgentService(
      agent: _agent(_textStream('main')),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
    final sub = VoiceChatSubagent(service: service, contextWindowCap: 100000);
    await sub.start();
    expect(sub.voiceSessionId, isNotNull);
    expect(service.shellJobOwnerSettleHandler, isNotNull);
    sub.steerUserText('привет');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await sub.flushSession();
    final sessions = await service.repo.list();
    final child = sessions.firstWhere((m) => m.id == sub.voiceSessionId);
    final session = await service.repo.open(child);
    final before = await session.getBranch();
    final messages = before
        .whereType<MessageRecord>()
        .map((record) => record.message)
        .toList();
    expect(
      messages.whereType<UserMessage>().any(
        (m) => (m.content as String).contains('привет'),
      ),
      isTrue,
    );
    await sub.compactOnClose();
    final reopened = await service.repo.open(child);
    final after = await reopened.getBranch();
    expect(after.length, greaterThanOrEqualTo(before.length));
    // The end-of-call pass always leaves a digest record, but it must not
    // hide the raw conversation: reopening the call still shows it.
    expect(
      after.any((record) => record.type == 'branch_summary'),
      isTrue,
      reason: 'after=${after.map((r) => r.type).toList()}',
    );
    expect(
      after.whereType<MessageRecord>().any(
        (record) =>
            record.message is UserMessage &&
            (record.message as UserMessage).content.toString().contains(
              'привет',
            ),
      ),
      isTrue,
    );
    final rows = await reopened.buildChatTranscriptRows();
    expect(
      rows.any(
        (row) =>
            row.message is UserMessage &&
            (row.message as UserMessage).content.toString().contains('привет'),
      ),
      isTrue,
    );
    sub.dispose();
    expect(service.shellJobOwnerSettleHandler, isNull);
  });

  test('voice child session applies its own context window cap', () {
    final main = Agent(
      model: Model(
        id: 'main-model',
        api: 'test',
        provider: 'test',
        baseUrl: 'https://example.com/v1',
        contextWindow: 500000,
        maxTokens: 4096,
      ),
      systemPrompt: 'test',
      streamFunction: _textStream('main'),
      toolRegistry: ToolRegistry(const []),
    );
    final service = AgentService(
      agent: main,
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
    final sub = VoiceChatSubagent(service: service, contextWindowCap: 200000);
    // Main keeps the full 500k window; the voice session uses its own 200k
    // limit for faster prompts/compaction.
    expect(main.state.model.contextWindow, 500000);
    expect(sub.agent.state.model.contextWindow, 200000);
    sub.dispose();
  });

  test('recent voice call sessions read the persisted call history', () async {
    final service = AgentService(
      agent: _agent(_textStream('main')),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
    service.session = await service.repo.create(
      JsonlSessionCreateOptions(cwd: '/sessions'),
    );
    await service.recordVoiceCall(
      title: 'про голосовых агентов',
      duration: const Duration(seconds: 42),
      transcript: const [
        (role: 'user', text: 'привет'),
        (role: 'assistant', text: 'да'),
      ],
      sessionId: 'voice-child-1',
    );
    final recent = await service.recentVoiceCallSessions();
    expect(recent.single.title, 'про голосовых агентов');
    expect(recent.single.duration, const Duration(seconds: 42));
    expect(recent.single.sessionId, 'voice-child-1');
  });

  test('recordVoiceCall materialises a voice-only main session so its id and '
      'its per-session voice settings survive the next launch', () async {
    final env = MemoryExecutionEnv();
    final mediaModels = MediaModelsStore.inMemory();
    final service = AgentService(
      agent: _agent(_textStream('main')),
      env: env,
      sessionsRoot: '/sessions',
      mediaModelsStore: mediaModels,
    );
    // A voice-only chat: the host allocated the session id eagerly (see
    // `initialize`) but the user never typed, so no JSONL exists yet — and
    // the panel stores the picked voice under exactly this id.
    service.sessionId = 'voice-main-1';
    await mediaModels.setVoiceSessionSettings(
      'voice-main-1',
      const VoiceSessionSettings(voice: 'maya'),
    );
    expect(await service.repo.list(), isEmpty);

    await service.recordVoiceCall(
      title: 'про голос',
      duration: const Duration(seconds: 12),
      transcript: const [
        (role: 'user', text: 'привет'),
        (role: 'assistant', text: 'да'),
      ],
      sessionId: 'voice-child-1',
      targetSessionId: 'voice-main-1',
    );

    // The card must land on disk: without a session file the next boot has
    // no row to resume, allocates a FRESH id and the voice settings keyed by
    // the old id are orphaned (the panel falls back to the global 'auto').
    final metas = await service.repo.list();
    expect(metas.map((m) => m.id), contains('voice-main-1'));
    expect(service.sessionId, 'voice-main-1');

    // A relaunched service resumes that same id and still sees the card.
    final relaunched = AgentService(
      agent: _agent(_textStream('main')),
      env: env,
      sessionsRoot: '/sessions',
      mediaModelsStore: mediaModels,
    );
    relaunched.session = await relaunched.repo.open(metas.single);
    relaunched.sessionId = 'voice-main-1';
    expect(
      (await relaunched.recentVoiceCallSessions()).single.sessionId,
      'voice-child-1',
    );
    expect(
      mediaModels.voiceSessionSettings(relaunched.sessionId)!.voice,
      'maya',
    );
  });

  test('recordVoiceCall flushes PersistentWebExecutionEnv so call survives immediate reload', () async {
    final store = InMemoryFsSnapshotStore();
    // Use a long debounce so an unflushed write would be lost on reload.
    final persisted = await PersistentWebExecutionEnv.restore(
      MemoryExecutionEnv(cwd: '/'),
      store,
      persistDelay: const Duration(minutes: 5),
    );
    final hydrating = HydratingEnv(inner: persisted, sandboxRoot: '/');
    final service = AgentService(
      agent: _agent(_textStream('main')),
      env: hydrating,
      sessionsRoot: '/sessions',
    );
    service.session = await service.repo.create(
      JsonlSessionCreateOptions(cwd: '/sessions'),
    );
    await service.recordVoiceCall(
      title: 'переживает перезагрузку',
      duration: const Duration(seconds: 19),
      transcript: const [
        (role: 'user', text: 'тест'),
        (role: 'assistant', text: 'готово'),
      ],
      sessionId: 'voice-child-reload',
    );
    // Simulate immediate page reload without calling persisted.flush() manually.
    persisted.dispose();

    final reloaded = await PersistentWebExecutionEnv.restore(
      MemoryExecutionEnv(cwd: '/'),
      store,
    );
    final serviceAfterReload = AgentService(
      agent: _agent(_textStream('main')),
      env: HydratingEnv(inner: reloaded, sandboxRoot: '/'),
      sessionsRoot: '/sessions',
    );
    final metas = await serviceAfterReload.repo.list();
    expect(metas, hasLength(1));
    serviceAfterReload.session = await serviceAfterReload.repo.open(
      metas.single,
    );
    final recent = await serviceAfterReload.recentVoiceCallSessions();
    expect(recent, hasLength(1));
    expect(recent.single.title, 'переживает перезагрузку');
    expect(recent.single.sessionId, 'voice-child-reload');
    reloaded.dispose();
  });

  test('a new voice call recalls the previous voice child session', () async {
    final service = AgentService(
      agent: _agent(_textStream('main')),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
    final created = await service.createVoiceChildSession(
      modelId: 'main-model',
    );
    expect(created, isNotNull);
    final firstId = (await created!.getMetadata()).id;
    await created.appendMessage(
      UserMessage.text('[voice from user] помнишь, о чём мы говорили?'),
    );
    await created.appendMessage(
      AssistantMessage(
        content: [TextContent(text: 'Да, про голосовых агентов.')],
        api: 'test',
        provider: 'test',
        model: 'main-model',
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: DateTime.now(),
      ),
    );

    final sub = VoiceChatSubagent(service: service);
    await sub.start();
    expect(sub.voiceSessionId, firstId);
    final texts = sub.agent.state.messages
        .whereType<UserMessage>()
        .map((message) => message.content)
        .whereType<String>()
        .join(' ');
    expect(texts, contains('помнишь, о чём мы говорили'));
    final replies = sub.agent.state.messages
        .whereType<AssistantMessage>()
        .expand((message) => message.content.whereType<TextContent>())
        .map((block) => block.text)
        .join(' ');
    expect(replies, contains('про голосовых агентов'));
    sub.dispose();
  });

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

  test('main->voice enqueueMessage wakes voice immediately via manager.events', () async {
    final env = MemoryExecutionEnv();
    final messaging = FileMessagingRepository(
      env: env,
      root: '/sessions/----/messages',
    );
    final manager = SubagentManager(
      parentSessionId: 'sess-1',
      messaging: messaging,
    )..mailboxPrefix = 'sess-1';
    final service = AgentService(
      agent: _agent(_textStream('main')),
      env: env,
      sessionsRoot: '/sessions',
    )..subagentManagerValue = manager;
    final sub = VoiceChatSubagent(service: service);
    sub.agent.streamFunction = _textStream('got main reply');
    await sub.start();

    await manager.enqueueMessage(
      'voice',
      SubagentMessage(
        fromId: 'main',
        text: 'slept 10.0s',
        sentAt: DateTime.utc(2026, 12, 28, 9, 18, 42).toIso8601String(),
      ),
    );
    // Allow microtasks + event-driven wake to run (well under the 1 s timer).
    await Future<void>.delayed(const Duration(milliseconds: 120));
    await sub.agent.waitForIdle();

    final seen = sub.agent.state.messages
        .whereType<UserMessage>()
        .map((m) => m.content.toString())
        .join('\n');
    expect(seen, contains('slept 10.0s'));
    sub.dispose();
  });

  test('mergeVoiceCallRows interleaves voice calls chronologically by timestamp', () {
    final t1 = DateTime.utc(2026, 12, 28, 10, 0);
    final t2 = DateTime.utc(2026, 12, 28, 10, 5);
    final t3 = DateTime.utc(2026, 12, 28, 10, 10);
    final t4 = DateTime.utc(2026, 12, 28, 10, 15);
    final t5 = DateTime.utc(2026, 12, 28, 10, 20);

    final rows = [
      FaChatMessage(role: 'user', content: 'msg-1', timestamp: t1),
      FaChatMessage(role: 'assistant', content: 'msg-2', timestamp: t3),
      FaChatMessage(role: 'system', content: 'no-ts'),
      FaChatMessage(role: 'user', content: 'msg-3', timestamp: t5),
    ];
    // Intentionally pass voice calls out of order plus one without timestamp.
    final calls = [
      AgentServiceInbox.voiceCallMessage(
        title: 'call-2',
        duration: const Duration(seconds: 20),
        transcript: const [],
        timestamp: t4,
      ),
      AgentServiceInbox.voiceCallMessage(
        title: 'call-0',
        duration: const Duration(seconds: 5),
        transcript: const [],
        timestamp: DateTime.utc(2026, 12, 28, 9, 55),
      ),
      AgentServiceInbox.voiceCallMessage(
        title: 'call-1',
        duration: const Duration(seconds: 10),
        transcript: const [],
        timestamp: t2,
      ),
      AgentServiceInbox.voiceCallMessage(
        title: 'call-no-ts',
        duration: const Duration(seconds: 1),
        transcript: const [],
      ),
    ];

    final merged = AgentServiceInbox.mergeVoiceCallRows(rows, calls);
    expect(
      merged.map((m) => m.content).toList(),
      ['call-0', 'msg-1', 'call-1', 'msg-2', 'no-ts', 'call-2', 'msg-3', 'call-no-ts'],
    );
    expect(AgentServiceInbox.mergeVoiceCallRows(rows, const []), same(rows));
    expect(
      AgentServiceInbox.mergeVoiceCallRows(const [], calls)
          .map((m) => m.content)
          .toList(),
      ['call-0', 'call-1', 'call-2', 'call-no-ts'],
    );
  });

  test('rebuilt and reloaded session interleaves voice calls between messages instead of grouping at the end', () async {
    final env = MemoryExecutionEnv();
    final service = AgentService(
      agent: _agent(_textStream('main')),
      env: env,
      sessionsRoot: '/sessions',
    );
    final session = await service.repo.create(
      JsonlSessionCreateOptions(cwd: '/sessions'),
    );
    service.session = session;

    await session.appendMessage(UserMessage.text('first text'));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await service.recordVoiceCall(
      title: 'first call',
      duration: const Duration(seconds: 12),
      transcript: const [(role: 'user', text: 'hi')],
      sessionId: 'voice-1',
    );
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await session.appendMessage(UserMessage.text('second text'));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await service.recordVoiceCall(
      title: 'second call',
      duration: const Duration(seconds: 25),
      transcript: const [(role: 'user', text: 'hello again')],
      sessionId: 'voice-2',
    );
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await session.appendMessage(UserMessage.text('third text'));

    await service.rebuildTranscriptFromSession();
    expect(
      service.messages.map((m) => '${m.role}:${m.content}').toList(),
      [
        'user:first text',
        'voiceCall:first call',
        'user:second text',
        'voiceCall:second call',
        'user:third text',
      ],
    );

    // Reload from persisted metadata into a fresh AgentService (loadSession path).
    final meta = await session.getMetadata();
    final reloaded = AgentService(
      agent: _agent(_textStream('main')),
      env: env,
      sessionsRoot: '/sessions',
    );
    await reloaded.loadSession(meta);
    expect(
      reloaded.messages.map((m) => '${m.role}:${m.content}').toList(),
      [
        'user:first text',
        'voiceCall:first call',
        'user:second text',
        'voiceCall:second call',
        'user:third text',
      ],
    );
  });

  test(
    'voice others wrapper mounts the deferred tool into the voice schema '
    'too (AIN voice call 2026-12-29: ain_tools stuck on "already loaded")',
    () async {
      final source = othersTool(
        description: 'Deferred tools (not loaded): aiin_tools',
        discoverableDocs: () => const {'aiin_tools': 'AIN account and model API'},
        onMount: (_) => 'MAIN MOUNTED',
      );
      final ain = AgentTool(
        name: 'aiin_tools',
        description: 'AIN account and model API',
        parameters: const {'type': 'object'},
        execute: (arguments, cancelToken, onUpdate) async =>
            ToolExecutionResult.text('ok'),
      );
      final registered = <AgentTool>[];
      final wrapped = voiceDeferredToolsTool(
        source: source,
        resolve: (name) async => name == 'aiin_tools' ? ain : null,
        register: registered.add,
      );

      final result = await wrapped.execute(
        {'tool_name': 'aiin_tools'},
        null,
        null,
      );

      expect(registered.single.name, 'aiin_tools');
      expect(
        result.content.whereType<TextContent>().single.text,
        contains('Loaded `aiin_tools` (now in the schema)'),
      );
      // Listing and unknown names still go to the main loader.
      final listing = await wrapped.execute(const {}, null, null);
      expect(
        listing.content.whereType<TextContent>().single.text,
        contains('Deferred tools'),
      );
      final unknown = await wrapped.execute(
        {'tool_name': 'nope'},
        null,
        null,
      );
      expect(unknown.content.whereType<TextContent>().single.text, 'MAIN MOUNTED');
      expect(registered, hasLength(1));
    },
  );
}
