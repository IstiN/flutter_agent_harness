// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:fa/voice/voice_agents_hub.dart';
import 'package:fa/voice/voice_chat_panel.dart';
import 'package:fa_ui/fa_ui.dart' as fa_ui;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeAsr implements AsrApi {
  @override
  Future<bool> get isAvailable async => true;
  @override
  Future<bool> requestAccess() async => true;
  @override
  Future<void> startRecording() async {}
  @override
  Future<AsrRecording> stopRecording() async =>
      (path: '/tmp/u.wav', durationMs: 1000, sampleRate: 16000);
  @override
  Future<Uint8List> readRecording(String path) async =>
      Uint8List.fromList([1, 2, 3]);
}

final class _FakeSink implements VoiceAudioSink {
  @override
  Future<void> play(Uint8List pcm16) async {}
  @override
  Future<void> clear() async {}
}

final class _FakeStt implements VoiceSttClient {
  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) async => 'hello';
}

final class _FakeTts implements VoiceTtsClient {
  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) async* {}
}

final class _FakeChat implements VoiceChatBridge {
  final deltas = StreamController<String>.broadcast();
  @override
  Stream<String> get assistantTextDeltas => deltas.stream;
  @override
  Stream<void> get assistantTurnCompletes => const Stream<void>.empty();
  @override
  void steerUserText(String text) {}
}

AgentService _agentService(
  ExecutionEnv env,
  fa_ui.MediaModelsStore store,
  String sessionId,
) => AgentService(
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
    streamFunction: (model, context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      final message = AssistantMessage(
        content: [TextContent(text: 'ok')],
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
    },
    toolRegistry: ToolRegistry(const []),
  ),
  env: env,
  sessionsRoot: '/sessions',
  mediaModelsStore: store,
  config: AgentConfig(
    providerKind: 'test',
    modelId: 'test-model',
    baseUrl: 'https://example.com',
    apiKey: '',
  ),
)..sessionId = sessionId;

final class _ToolFakeLive extends VoiceLiveService {
  _ToolFakeLive({required super.asr, required super.service, super.chat});

  List<VoiceToolActivity> _tools = const [];

  @override
  List<VoiceToolActivity> get toolActivities => _tools;

  void setTools(List<VoiceToolActivity> tools) {
    _tools = List.unmodifiable(tools);
    notifyListeners();
  }

  List<VoiceTranscriptEntry> _lines = const [];

  @override
  List<VoiceTranscriptEntry> get transcriptLines => _lines;

  void setLines(List<VoiceTranscriptEntry> lines) {
    _lines = List.unmodifiable(lines);
    notifyListeners();
  }
}

final class _TranscriptFakeLive extends VoiceLiveService {
  _TranscriptFakeLive({required super.asr, required super.service});

  List<VoiceTranscriptEntry> _lines = const [];

  @override
  List<VoiceTranscriptEntry> get transcriptLines => _lines;

  void setLines(List<VoiceTranscriptEntry> lines) {
    _lines = List.unmodifiable(lines);
    notifyListeners();
  }
}

VoiceLiveService _live(AgentService agent, AsrApi asr) => VoiceLiveService(
  service: agent,
  asr: asr,
  stt: _FakeStt(),
  tts: _FakeTts(),
  sink: _FakeSink(),
  chat: _FakeChat(),
);

Future<fa_ui.MediaModelsStore> _store() async {
  final store = fa_ui.MediaModelsStore.inMemory();
  await store.setOverride(
    fa_ui.MediaSlot.audioTts,
    const fa_ui.MediaSlotOverride(
      providerKind: 'openai-completions',
      baseUrl: 'https://example.com/v1',
      modelId: 'kokoro-82m',
      voice: 'af_heart',
      voiceSpeed: 1.0,
    ),
  );
  return store;
}

void main() {
  testWidgets(
    'voice panel lists agents, switches between them and keeps per-session settings',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);
      final env = MemoryExecutionEnv();
      final storeA = await _store();
      final storeB = await _store();
      final agentA = _agentService(env, storeA, 'sess-a');
      final agentB = _agentService(env, storeB, 'sess-b');
      final hub = VoiceAgentsHub();
      final asr = _FakeAsr();
      final liveA = _live(agentA, asr);
      final liveB = _live(agentB, asr);
      addTearDown(hub.detach);
      addTearDown(agentA.dispose);
      addTearDown(agentB.dispose);
      addTearDown(liveA.dispose);
      addTearDown(liveB.dispose);
      hub.register(
        sessionId: 'sess-a',
        title: 'Alpha voice',
        service: liveA,
        agentService: agentA,
      );
      hub.register(
        sessionId: 'sess-b',
        title: 'Beta voice',
        service: liveB,
        agentService: agentB,
      );
      await tester.runAsync(() => liveA.start());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: VoiceChatPanelView(hub: hub)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('VOICE AGENTS'), findsOneWidget);
      expect(find.byKey(const ValueKey('voice-agent-sess-a')), findsOneWidget);
      expect(find.byKey(const ValueKey('voice-agent-sess-b')), findsOneWidget);
      expect(find.byKey(const ValueKey('voice-chat-end')), findsOneWidget);
      // Mini call tiles carry per-agent mute/end actions, and the header
      // carries mute-all/unmute-all for the whole group.
      expect(
        find.byKey(const ValueKey('voice-agents-mute-all')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('voice-agent-mute-sess-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('voice-agent-end-sess-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('voice-agent-pause-sess-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('voice-agent-stop-sess-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('voice-agent-start-sess-b')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('voice-agent-pause-sess-a')));
      await tester.pump();
      expect(liveA.playbackPaused, isTrue);
      expect(find.text('Paused'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('voice-agent-pause-sess-a')));
      await tester.pump();
      expect(liveA.playbackPaused, isFalse);
      await tester.tap(find.byKey(const ValueKey('voice-agent-stop-sess-a')));
      await tester.pump();
      expect(liveA.playbackPaused, isFalse);
      await tester.tap(find.byKey(const ValueKey('voice-agent-mute-sess-a')));
      await tester.pump();
      expect(liveA.muted, isTrue);
      expect(find.text('Unmute all'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('voice-agents-mute-all')));
      await tester.pump();
      expect(liveA.muted, isFalse);
      expect(find.text('Mute all'), findsOneWidget);

      // There is no selected-agent state: tapping a tile does not switch
      // the stage; the stage and bottom controls are group-wide.
      await tester.tap(find.byKey(const ValueKey('voice-agent-sess-b')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('voice-chat-mute')), findsOneWidget);

      // Per-agent settings live on the tile and edit only that session's
      // store; the stage popover edits the active anchor.
      await tester.tap(
        find.byKey(const ValueKey('voice-agent-settings-sess-b')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('voice-live-voice-af_bella')));
      await tester.pump();
      expect(storeB.voiceSessionSettings('sess-b')!.voice, 'af_bella');
      expect(storeA.voiceSessionSettings('sess-a'), isNull);
      await tester.tap(find.byKey(const ValueKey('voice-live-voice-reset')));
      await tester.pump();
      expect(storeB.voiceSessionSettings('sess-b'), isNull);
      Navigator.of(tester.element(find.byType(Dialog).last)).pop();
      await tester.pumpAndSettle();

      // Group mute on the bottom controls covers all active agents.
      await tester.tap(find.byKey(const ValueKey('voice-chat-mute')));
      await tester.pump();
      expect(liveA.muted, isTrue);
      await tester.tap(find.byKey(const ValueKey('voice-chat-mute')));
      await tester.pump();
      expect(liveA.muted, isFalse);
      await tester.runAsync(() => liveA.stop());
    },
  );

  testWidgets('tool calls are visualized in the selected agent stage', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final env = MemoryExecutionEnv();
    final store = await _store();
    final agent = _agentService(env, store, 'sess-tool');
    final hub = VoiceAgentsHub();
    final live = _ToolFakeLive(asr: _FakeAsr(), service: agent);
    addTearDown(hub.detach);
    addTearDown(live.dispose);
    addTearDown(agent.dispose);
    hub.register(
      sessionId: 'sess-tool',
      title: 'Tool agent',
      folder: 'dmtools',
      service: live,
      agentService: agent,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: VoiceChatPanelView(hub: hub)),
      ),
    );
    live.setTools(const [
      VoiceToolActivity(
        id: 'call-1',
        name: 'bash',
        summary: 'git status --short',
      ),
    ]);
    await tester.pump();
    expect(
      find.byKey(const ValueKey('voice-chat-tools-sess-tool')),
      findsOneWidget,
    );
    expect(find.text('Running tool'), findsOneWidget);
    expect(find.text('bash'), findsWidgets);
    expect(find.text('git status --short'), findsOneWidget);
    expect(find.text('Shared transcript'), findsOneWidget);
    expect(find.text('Voice settings'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('voice-chat-state-sess-tool')),
      findsNothing,
    );

    live.setTools(const [
      VoiceToolActivity(
        id: 'call-1',
        name: 'bash',
        summary: 'git status --short',
        running: false,
        result: 'clean working tree',
      ),
    ]);
    await tester.pump();
    expect(find.text('Tool'), findsOneWidget);
    expect(find.text('clean working tree'), findsOneWidget);
  });

  testWidgets(
    'agent tile settings popover and central Start calls all agents',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);
      final env = MemoryExecutionEnv();
      final storeA = await _store();
      final storeB = await _store();
      final agentA = _agentService(env, storeA, 'sess-a');
      final agentB = _agentService(env, storeB, 'sess-b');
      final hub = VoiceAgentsHub();
      final asr = _FakeAsr();
      final liveA = _live(agentA, asr);
      final liveB = _live(agentB, asr);
      addTearDown(() async {
        await liveA.stop();
        await liveB.stop();
        hub.detach();
        liveA.dispose();
        liveB.dispose();
        agentA.dispose();
        agentB.dispose();
      });
      hub.register(
        sessionId: 'sess-a',
        title: 'Alpha',
        folder: 'ai_kb',
        service: liveA,
        agentService: agentA,
      );
      hub.register(
        sessionId: 'sess-b',
        title: 'Beta',
        folder: 'dmtools',
        service: liveB,
        agentService: agentB,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: VoiceChatPanelView(hub: hub)),
        ),
      );
      await tester.pumpAndSettle();

      // Voice settings live in the agent tile too: the dialog edits only
      // that agent's session settings.
      await tester.tap(
        find.byKey(const ValueKey('voice-agent-settings-sess-b')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('voice-live-voice-af_bella')));
      await tester.pump();
      expect(storeB.voiceSessionSettings('sess-b')!.voice, 'af_bella');
      expect(storeA.voiceSessionSettings('sess-a'), isNull);
      Navigator.of(
        tester.element(find.byKey(const ValueKey('voice-live-voice-reset'))),
      ).pop();
      await tester.pumpAndSettle();

      // The central Start call starts the whole group (both agents); the
      // tile phone buttons remain individual.
      await tester.tap(find.byKey(const ValueKey('voice-chat-start')));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pump();
      expect(liveA.isActive, isTrue);
      expect(liveB.isActive, isTrue);
      // The central End call ends the WHOLE group (both agents go idle).
      await tester.tap(find.byKey(const ValueKey('voice-chat-end')));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pump();
      expect(liveA.isActive, isFalse);
      expect(liveB.isActive, isFalse);

      // A tile phone button starts ONLY that agent.
      await tester.tap(find.byKey(const ValueKey('voice-agent-start-sess-b')));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pump();
      expect(liveA.isActive, isFalse);
      expect(liveB.isActive, isTrue);
      await tester.runAsync(() => liveB.stop());
      await tester.pump();
    },
  );

  testWidgets('the stage shows the shared transcript of the call', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);
    final env = MemoryExecutionEnv();
    final store = await _store();
    final agent = _agentService(env, store, 'sess-shared');
    final hub = VoiceAgentsHub();
    final live = _TranscriptFakeLive(asr: _FakeAsr(), service: agent);
    addTearDown(() {
      hub.detach();
      live.dispose();
      agent.dispose();
    });
    hub.register(
      sessionId: 'sess-shared',
      title: 'Alpha',
      service: live,
      agentService: agent,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: VoiceChatPanelView(hub: hub)),
      ),
    );
    live.setLines([
      VoiceTranscriptEntry(
        role: 'user',
        text: 'привет, слышишь?',
        at: DateTime(2026, 12, 23, 21),
      ),
      VoiceTranscriptEntry(
        role: 'assistant',
        text: 'Да, слышу.',
        at: DateTime(2026, 12, 23, 21, 1),
      ),
    ]);
    await tester.pump();
    expect(
      find.byKey(const ValueKey('voice-chat-shared-transcript')),
      findsOneWidget,
    );
    expect(find.text('привет, слышишь?'), findsOneWidget);
    expect(find.text('Да, слышу.'), findsOneWidget);
  });
  testWidgets('a single voice agent still shows its tile and recent calls', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1000, 700);
    addTearDown(tester.view.reset);
    final env = MemoryExecutionEnv();
    final agent = _agentService(env, await _store(), 'sess-only');
    final hub = VoiceAgentsHub();
    final live = _live(agent, _FakeAsr());
    addTearDown(() async {
      await live.stop();
      hub.detach();
      live.dispose();
      agent.dispose();
    });
    hub.register(
      sessionId: 'sess-only',
      title: 'Only agent',
      folder: 'dmtools',
      service: live,
      agentService: agent,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: VoiceChatPanelView(hub: hub)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('VOICE AGENTS'), findsOneWidget);
    expect(find.byKey(const ValueKey('voice-agent-sess-only')), findsOneWidget);
    expect(find.text('Only agent'), findsOneWidget);
    expect(find.text('Shared transcript'), findsOneWidget);
  });

  testWidgets('agent tile remove button drops the agent from the call', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1000, 700);
    addTearDown(tester.view.reset);
    final env = MemoryExecutionEnv();
    final agentA = _agentService(env, await _store(), 'sess-a');
    final agentB = _agentService(env, await _store(), 'sess-b');
    final hub = VoiceAgentsHub();
    final liveA = _live(agentA, _FakeAsr());
    final liveB = _live(agentB, _FakeAsr());
    addTearDown(() async {
      await liveA.stop();
      await liveB.stop();
      hub.detach();
      liveA.dispose();
      liveB.dispose();
      agentA.dispose();
      agentB.dispose();
    });
    hub.register(
      sessionId: 'sess-a',
      title: 'Alpha',
      service: liveA,
      agentService: agentA,
    );
    hub.register(
      sessionId: 'sess-b',
      title: 'Beta',
      service: liveB,
      agentService: agentB,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: VoiceChatPanelView(hub: hub)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('voice-agent-sess-b')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('voice-agent-remove-sess-b')));
    await tester.pumpAndSettle();
    expect(hub.entry('sess-b'), isNull);
    expect(find.byKey(const ValueKey('voice-agent-sess-b')), findsNothing);
    expect(hub.entry('sess-a'), isNotNull);
  });

  testWidgets('many tool cards never overflow the stage', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1000, 520);
    addTearDown(tester.view.reset);
    final env = MemoryExecutionEnv();
    final agent = _agentService(env, await _store(), 'sess-tools');
    final hub = VoiceAgentsHub();
    final live = _ToolFakeLive(asr: _FakeAsr(), service: agent);
    addTearDown(() {
      hub.detach();
      live.dispose();
      agent.dispose();
    });
    hub.register(
      sessionId: 'sess-tools',
      title: 'Tools',
      folder: 'dmtools',
      service: live,
      agentService: agent,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: VoiceChatPanelView(hub: hub)),
      ),
    );
    live.setTools([
      for (var i = 0; i < 5; i++)
        VoiceToolActivity(
          id: 'call-$i',
          name: 'bash',
          summary: 'very long command summary line $i ' * 4,
          running: i == 4,
        ),
    ]);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('voice-chat-tools-sess-tools')),
      findsWidgets,
    );
    expect(find.text('bash'), findsNWidgets(5));
  });

  testWidgets(
    'shared transcript places later tool calls after earlier messages',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1200, 900);
      addTearDown(tester.view.reset);
      final env = MemoryExecutionEnv();
      final agent = _agentService(env, await _store(), 'sess-order');
      final hub = VoiceAgentsHub();
      final live = _ToolFakeLive(asr: _FakeAsr(), service: agent);
      addTearDown(() {
        hub.detach();
        live.dispose();
        agent.dispose();
      });
      hub.register(
        sessionId: 'sess-order',
        title: 'Order agent',
        service: live,
        agentService: agent,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: VoiceChatPanelView(hub: hub)),
        ),
      );
      live.setLines([
        VoiceTranscriptEntry(
          role: 'user',
          text: 'Давай ещё раз попробуем.',
          at: DateTime(2026, 12, 8, 23, 21),
        ),
        VoiceTranscriptEntry(
          role: 'assistant',
          text: 'Запускаю ещё раз.',
          at: DateTime(2026, 12, 8, 23, 21, 30),
        ),
      ]);
      live.setTools([
        VoiceToolActivity(
          id: 'bash-1',
          name: 'bash',
          summary: 'python3 -c sleep',
          running: false,
          result: 'voice: slept 10.0s',
          at: DateTime(2026, 12, 8, 23, 22),
        ),
        VoiceToolActivity(
          id: 'msg-1',
          name: 'agent_message',
          summary: 'Голосовой агент',
          running: false,
          at: DateTime(2026, 12, 8, 23, 22, 5),
        ),
      ]);
      await tester.pump();

      final userY = tester.getTopLeft(find.text('Давай ещё раз попробуем.')).dy;
      final replyY = tester.getTopLeft(find.text('Запускаю ещё раз.')).dy;
      final bashY = tester.getTopLeft(find.text('bash')).dy;
      final messageY = tester.getTopLeft(find.text('agent_message')).dy;
      expect(userY, lessThan(replyY));
      expect(replyY, lessThan(bashY));
      expect(bashY, lessThan(messageY));
      // Tool cards live inside the shared transcript list, not in a clipped
      // strip above it.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('voice-chat-shared-transcript')),
          matching: find.text('agent_message'),
        ),
        findsOneWidget,
      );
      expect(find.text('voice: slept 10.0s'), findsOneWidget);
    },
  );

}
