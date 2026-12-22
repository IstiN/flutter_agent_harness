// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.
//
/// Golden for the voice2voice live overlay over the active chat session
/// (issue #2813): the Gemini-Live-style surface pinned on top of ChatScreen.
library;

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show Size;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/screens/chat_screen.dart';
import 'package:fa_ui/fa_ui.dart' as fa_ui;
import 'package:flutter/material.dart' show Center, SizedBox, ValueKey;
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
  }) async => 'what is our plan for today';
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

AgentService _fakeService(
  ExecutionEnv env, {
  fa_ui.MediaModelsStore? mediaModelsStore,
}) => AgentService(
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
  mediaModelsStore: mediaModelsStore,
  config: AgentConfig(
    providerKind: 'test',
    modelId: 'test-model',
    baseUrl: 'https://example.com',
    apiKey: '',
  ),
);

Future<void> _pumpVoiceOverlay(
  WidgetTester tester, {
  required Size size,
}) async {
  final env = MemoryExecutionEnv();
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
  final chat = _fakeService(env, mediaModelsStore: store)
    ..sessionId = 'fake-session';
  final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
    ..addSession('fake-session', chat);
  final asr = _FakeAsr();
  final service = VoiceLiveService(
    service: chat,
    asr: asr,
    stt: _FakeStt(),
    tts: _FakeTts(),
    sink: _FakeSink(),
    chat: _FakeChat(),
  );
  addTearDown(chat.dispose);
  addTearDown(service.dispose);
  await tester.runAsync(() => service.start());
  await pumpGolden(
    tester,
    ChatScreen(manager: manager, asr: asr, voiceLive: service),
    size: size,
    theme: buildFahTheme(),
    wrap: (child) => child,
  );
  await tester.runAsync(() => service.stop());
}

void main() {
  setUpAll(ensureGoldenFonts);

  testWidgets('voice live overlay over active chat — phone', (tester) async {
    await _pumpVoiceOverlay(tester, size: goldenSizePhone);
    await expectGolden(tester, 'voice_live_overlay_phone');
  });

  testWidgets('voice live overlay session voice controls — desktop', (
    tester,
  ) async {
    await _pumpVoiceOverlay(tester, size: goldenSizeDesktop);
    await expectGolden(tester, 'voice_live_overlay_session_controls');
  });

  testWidgets('listening waveform arms — mic level drives the waves', (
    tester,
  ) async {
    await pumpGolden(
      tester,
      Center(
        child: SizedBox(
          width: 560,
          child: fa_ui.FaVoiceLiveOverlay(
            state: VoiceTurnState.listening,
            meterLevel: 0.65,
            wavePhase: 0.3,
            voicePresets: const [
              fa_ui.FaVoicePreset(id: 'auto', label: 'Auto'),
              fa_ui.FaVoicePreset(id: 'maya', label: 'Maya'),
            ],
            voice: 'maya',
            voiceSpeed: 1.2,
            onVoiceChanged: (_) {},
            onVoiceSpeedChanged: (_) {},
            onResetVoiceSettings: () {},
          ),
        ),
      ),
      size: goldenSizeWide,
      theme: buildFahTheme(),
      wrap: (child) => child,
    );
    await expectGolden(tester, 'voice_live_wave_arms');
  });

  testWidgets('voice settings popover — Grok-style session controls', (
    tester,
  ) async {
    await pumpGolden(
      tester,
      Center(
        child: SizedBox(
          width: 560,
          child: fa_ui.FaVoiceLiveOverlay(
            state: VoiceTurnState.listening,
            meterLevel: 0.65,
            wavePhase: 0.3,
            voicePresets: const [
              fa_ui.FaVoicePreset(
                id: 'maya',
                label: 'Maya',
                trait: 'Warm & friendly',
              ),
              fa_ui.FaVoicePreset(
                id: 'atlas',
                label: 'Atlas',
                trait: 'Firm & reassuring',
              ),
              fa_ui.FaVoicePreset(
                id: 'aurora',
                label: 'Aurora',
                trait: 'Serene & steady',
              ),
              fa_ui.FaVoicePreset(
                id: 'castor',
                label: 'Castor',
                trait: 'Easygoing & real',
              ),
            ],
            voice: 'atlas',
            voiceSpeed: 1.6,
            voiceLanguage: 'auto',
            onChooseModels: () {},
            onVoiceChanged: (_) {},
            onVoiceSpeedChanged: (_) {},
            onVoiceLanguageChanged: (_) {},
            onResetVoiceSettings: () {},
          ),
        ),
      ),
      size: goldenSizeDesktop,
      theme: buildFahTheme(),
      wrap: (child) => child,
    );
    await tester.tap(find.byKey(const ValueKey('voice-live-models')));
    await tester.pumpAndSettle();
    await expectGolden(tester, 'voice_live_voice_settings_popover');
  });
}
