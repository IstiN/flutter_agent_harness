// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.
//
/// Golden for the native Voice Chat panel (Teams/Zoom-style call surface
/// with the voice-agent roster and per-agent settings).
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:fa/voice/voice_agents_hub.dart';
import 'package:fa/voice/voice_chat_panel.dart';
import 'package:fa_ui/fa_ui.dart' as fa_ui;
import 'package:flutter/material.dart' show SizedBox;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_test_helper.dart';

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
  }) async => 'привет как дела';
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

AgentService _service(
  ExecutionEnv env,
  fa_ui.MediaModelsStore store,
  String id,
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
)..sessionId = id;

Future<void> _pumpPanel(WidgetTester tester) async {
  final env = MemoryExecutionEnv();
  final storeA = fa_ui.MediaModelsStore.inMemory();
  await storeA.setOverride(
    fa_ui.MediaSlot.audioTts,
    const fa_ui.MediaSlotOverride(
      providerKind: 'openai-completions',
      baseUrl: 'https://example.com/v1',
      modelId: 'kokoro-82m',
      voice: 'af_heart',
      voiceSpeed: 1.0,
    ),
  );
  final storeB = fa_ui.MediaModelsStore.inMemory();
  await storeB.setOverride(
    fa_ui.MediaSlot.audioTts,
    const fa_ui.MediaSlotOverride(
      providerKind: 'openai-completions',
      baseUrl: 'https://example.com/v1',
      modelId: 'kokoro-82m',
      voice: 'am_adam',
      voiceSpeed: 1.2,
    ),
  );
  final agentA = _service(env, storeA, 'sess-a');
  final agentB = _service(env, storeB, 'sess-b');
  final hub = VoiceAgentsHub();
  final asr = _FakeAsr();
  final liveA = VoiceLiveService(
    service: agentA,
    asr: asr,
    stt: _FakeStt(),
    tts: _FakeTts(),
    sink: _FakeSink(),
    chat: _FakeChat(),
  );
  final liveB = VoiceLiveService(
    service: agentB,
    asr: asr,
    stt: _FakeStt(),
    tts: _FakeTts(),
    sink: _FakeSink(),
    chat: _FakeChat(),
  );
  addTearDown(hub.detach);
  addTearDown(agentA.dispose);
  addTearDown(agentB.dispose);
  addTearDown(liveA.dispose);
  addTearDown(liveB.dispose);
  hub.register(
    sessionId: 'sess-a',
    title: 'Product planning',
    service: liveA,
    agentService: agentA,
  );
  hub.register(
    sessionId: 'sess-b',
    title: 'VoiceBox demo',
    service: liveB,
    agentService: agentB,
  );
  await tester.runAsync(() => liveA.start());
  await pumpGolden(
    tester,
    SizedBox(width: 640, height: 560, child: VoiceChatPanelView(hub: hub)),
    size: goldenSizeWide,
    theme: buildFahTheme(),
    wrap: (child) => child,
  );
  await tester.runAsync(() => liveA.stop());
}

void main() {
  setUpAll(ensureGoldenFonts);

  testWidgets('voice chat panel — teams-style call surface with roster', (
    tester,
  ) async {
    await _pumpPanel(tester);
    await expectGolden(tester, 'voice_chat_panel');
  });
}
