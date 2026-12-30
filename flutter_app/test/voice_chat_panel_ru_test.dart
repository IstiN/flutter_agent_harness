// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2865 AC1: with `Locale('ru')` the native Voice Chat panel renders
/// Russian chrome — headings, empty state, every agent-status branch,
/// You/You→agent transcript labels, the shared-transcript header and the
/// tool-activity labels — while tool names and transcript text stay
/// verbatim (data, not chrome). English locale still renders English.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:fa/l10n/app_localizations.dart';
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
  }) async => 'привет';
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

/// A live service whose observable panel inputs are overridden so every
/// `_agentStatus` branch is reachable without driving real audio edges.
final class _FakeStatusLive extends VoiceLiveService {
  _FakeStatusLive({required super.asr, required super.service});

  bool active = false;
  bool needsSetup = false;
  bool paused = false;
  bool micSuspendedFlag = false;
  VoiceTurnState turnState = VoiceTurnState.idle;
  List<VoiceToolActivity> tools = const [];
  List<VoiceTranscriptEntry> lines = const [];
  bool recording = false;
  String liveTranscript = '';

  @override
  bool get isActive => active;
  @override
  bool get needsModelSetup => needsSetup;
  @override
  bool get playbackPaused => paused;
  @override
  bool get micSuspended => micSuspendedFlag;
  @override
  VoiceTurnState get state => turnState;
  @override
  List<VoiceToolActivity> get toolActivities => tools;
  @override
  List<VoiceTranscriptEntry> get transcriptLines => lines;
  @override
  bool get isRecording => recording;
  @override
  String get transcript => liveTranscript;

  void ping() => notifyListeners();
}

AgentService _agentService(
  ExecutionEnv env,
  fa_ui.MediaModelsStore store,
  String sessionId,
) =>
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

Future<VoiceAgentsHub> _pumpRu(
  WidgetTester tester,
  List<(_FakeStatusLive, String)> agents, {
  Size size = const Size(1200, 800),
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final env = MemoryExecutionEnv();
  final hub = VoiceAgentsHub();
  addTearDown(hub.detach);
  for (final (live, title) in agents) {
    final service = live.service as AgentService;
    addTearDown(service.dispose);
    addTearDown(live.dispose);
    hub.register(
      sessionId: service.sessionId!,
      title: title,
      service: live,
      agentService: service,
    );
  }
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('ru'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: VoiceChatPanelView(hub: hub)),
    ),
  );
  await tester.pumpAndSettle();
  return hub;
}

var _liveCounter = 0;

_FakeStatusLive _live(ExecutionEnv env, fa_ui.MediaModelsStore store) {
  _liveCounter += 1;
  return _FakeStatusLive(
    asr: _FakeAsr(),
    service: _agentService(env, store, 'sess-$_liveCounter'),
  );
}

void main() {
  testWidgets('ru: empty state renders Russian copy', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(800, 600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('ru'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: VoiceChatPanelView(hub: VoiceAgentsHub()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Голосовые агенты'), findsOneWidget);
    expect(find.textContaining('Начните голосовой звонок'), findsOneWidget);
    expect(find.text('Voice agents'), findsNothing);
    expect(find.textContaining('Start a voice call'), findsNothing);
  });

  testWidgets('ru: roster heading and every status branch render Russian', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    final store = await _store();
    final needsModels = _live(env, store)..needsSetup = true;
    final listening = _live(env, store)
      ..active = true
      ..turnState = VoiceTurnState.listening;
    final hub = await _pumpRu(tester, [
      (needsModels, 'Alpha'),
      (listening, 'Beta'),
    ]);
    expect(find.text('ГОЛОСОВЫЕ АГЕНТЫ'), findsOneWidget);
    expect(find.text('Нужны модели'), findsOneWidget);
    expect(find.text('Слушаю…'), findsOneWidget);
    expect(find.text('VOICE AGENTS'), findsNothing);
    expect(find.text('Needs models'), findsNothing);
    expect(find.text('Listening…'), findsNothing);

    // Idle+active → Запуск…; thinking; speaking.
    needsModels
      ..needsSetup = false
      ..active = true
      ..turnState = VoiceTurnState.idle
      ..ping();
    await tester.pump();
    expect(find.text('Запуск…'), findsOneWidget);
    needsModels.turnState = VoiceTurnState.thinking;
    needsModels.ping();
    await tester.pump();
    expect(find.text('Думаю…'), findsOneWidget);
    needsModels.turnState = VoiceTurnState.speaking;
    needsModels.ping();
    await tester.pump();
    expect(find.text('Говорю'), findsOneWidget);

    // Paused wins over the turn state.
    needsModels.paused = true;
    needsModels.ping();
    await tester.pump();
    expect(find.text('Пауза'), findsOneWidget);
    needsModels.paused = false;

    // In-call: mic suspended while listening.
    needsModels.micSuspendedFlag = true;
    needsModels.turnState = VoiceTurnState.listening;
    needsModels.ping();
    await tester.pump();
    expect(find.text('В звонке'), findsOneWidget);
    needsModels.micSuspendedFlag = false;

    // Running tool: the surrounding label is chrome, the tool name is data.
    needsModels.tools = [
      VoiceToolActivity(
        id: 't1',
        name: 'bash',
        summary: 'git status --short',
        at: DateTime(2026, 12, 30, 10),
      ),
    ];
    needsModels.ping();
    await tester.pump();
    expect(find.text('Выполняется bash…'), findsOneWidget);
    expect(find.textContaining('Running bash'), findsNothing);
  });

  testWidgets('ru: shared transcript header, You labels and empty copy', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    final store = await _store();
    final live = _live(env, store)
      ..active = true
      ..turnState = VoiceTurnState.listening;
    await _pumpRu(tester, [(live, 'Альфа')]);
    expect(find.text('Общий транскрипт'), findsOneWidget);
    expect(find.text('Все голосовые агенты в этом звонке'), findsOneWidget);
    expect(find.text('Shared transcript'), findsNothing);

    // Empty transcript copy.
    expect(find.textContaining('Здесь появится транскрипт'), findsOneWidget);
    expect(find.textContaining('Call transcript will appear'), findsNothing);

    // Persisted lines: user rows say Вы, assistant rows keep the agent
    // title; the live line says Вы → {agent}. Transcript text stays data.
    live.lines = [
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
    ];
    live.liveTranscript = 'и ещё добавляю';
    live.recording = true;
    live.ping();
    await tester.pump();
    expect(find.text('Вы'), findsWidgets);
    expect(find.text('Вы → Альфа'), findsOneWidget);
    expect(find.text('Альфа'), findsWidgets);
    expect(find.text('привет, слышишь?'), findsOneWidget);

    // The call controls' mic row keeps its localized You label.
    expect(find.text('Вы'), findsWidgets);
    expect(find.text('You'), findsNothing);
  });

  testWidgets('ru: tool activity cards keep tool data verbatim', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    final store = await _store();
    final live = _live(env, store)
      ..active = true
      ..turnState = VoiceTurnState.listening;
    await _pumpRu(tester, [(live, 'Альфа')]);
    live.tools = [
      VoiceToolActivity(
        id: 't1',
        name: 'web_search',
        summary: 'searching the web',
        at: DateTime(2026, 12, 30, 10),
      ),
      const VoiceToolActivity(
        id: 't2',
        name: 'read_file',
        summary: 'reading a file',
        running: false,
        result: 'done',
      ),
      const VoiceToolActivity(
        id: 't3',
        name: 'write_file',
        summary: 'writing',
        running: false,
        isError: true,
        result: 'disk full',
      ),
    ];
    live.ping();
    await tester.pump();
    expect(find.text('Выполняется инструмент'), findsOneWidget);
    expect(find.text('Ошибка инструмента'), findsOneWidget);
    expect(find.text('Инструмент'), findsWidgets);
    expect(find.text('Running tool'), findsNothing);
    expect(find.text('Tool failed'), findsNothing);
    // Tool data stays verbatim.
    expect(find.text('web_search'), findsWidgets);
    expect(find.text('reading a file'), findsOneWidget);
  });

  testWidgets('en: the same panel still renders English', (tester) async {
    final env = MemoryExecutionEnv();
    final store = await _store();
    final live = _live(env, store)
      ..active = true
      ..turnState = VoiceTurnState.listening;
    final hub = await _pumpRu(tester, [(live, 'Alpha')]);
    // Re-pump in English (same tree, other locale).
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: VoiceChatPanelView(hub: hub)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('VOICE AGENTS'), findsOneWidget);
    expect(find.text('Слушаю…'), findsNothing);
    expect(find.text('Общий транскрипт'), findsNothing);
    expect(find.text('Все голосовые агенты в этом звонке'), findsNothing);
  });
}
