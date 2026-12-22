// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:fa/ui/screens/chat_screen.dart';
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
  watchExternalSessions: false,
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

void main() {
  testWidgets('voice live toggle opens and closes the overlay', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1400, 900);
    addTearDown(tester.view.reset);
    final env = MemoryExecutionEnv();
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
      ..addSession('fake-session', _fakeService(env));
    final asr = _FakeAsr();
    final service = VoiceLiveService(
      asr: asr,
      stt: _FakeStt(),
      tts: _FakeTts(),
      sink: _FakeSink(),
      chat: _FakeChat(),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(manager: manager, asr: asr, voiceLive: service),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('voice-live-toggle')), findsOneWidget);
    expect(find.byType(fa_ui.FaVoiceLiveOverlay), findsNothing);
    await tester.tap(find.byKey(const ValueKey('voice-live-toggle')));
    await tester.pumpAndSettle();
    expect(find.byType(fa_ui.FaVoiceLiveOverlay), findsOneWidget);
    expect(find.text('Listening…'), findsOneWidget);

    // Manager bookkeeping (lazy names/previews) must not tear down live
    // voice while the agent is still answering.
    manager.notifySessionListeners();
    await tester.pump();
    expect(service.isActive, isTrue);
    expect(find.byType(fa_ui.FaVoiceLiveOverlay), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('voice-live-close')));
    await tester.pump();
    expect(service.isRecording, isFalse);
    await tester.runAsync(() => service.stop());
    await tester.pumpAndSettle();
    expect(service.isActive, isFalse);
    expect(find.byType(fa_ui.FaVoiceLiveOverlay), findsNothing);
    service.dispose();
  });
  testWidgets(
    'missing voice models show the setup card with model pickers instead of '
    'falling back to another provider',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1400, 900);
      addTearDown(tester.view.reset);
      final env = MemoryExecutionEnv();
      final chat = _fakeService(env);
      final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
        ..addSession('fake-session', chat);
      final asr = _FakeAsr();
      final service = VoiceLiveService(service: chat, asr: asr);
      addTearDown(service.dispose);
      addTearDown(chat.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: ChatScreen(manager: manager, asr: asr, voiceLive: service),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('voice-live-toggle')));
      await tester.pumpAndSettle();
      expect(service.isActive, isTrue);
      expect(service.needsAsrModel, isTrue);
      expect(service.needsTtsModel, isTrue);
      expect(service.isRecording, isFalse);
      expect(find.byKey(const ValueKey('voice-live-setup')), findsOneWidget);
      expect(find.text('Choose ASR model'), findsOneWidget);
      expect(find.text('Choose TTS model'), findsOneWidget);
      expect(find.byKey(const ValueKey('voice-live-waveform')), findsNothing);
    },
  );

  testWidgets(
    "overlay voice and speed controls write this session's overrides",
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1400, 900);
      addTearDown(tester.view.reset);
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
      addTearDown(service.dispose);
      addTearDown(chat.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: ChatScreen(manager: manager, asr: asr, voiceLive: service),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('voice-live-toggle')));
      await tester.pumpAndSettle();
      // Voice/speed are hidden behind the gear popover (Grok-style bar).
      expect(
        find.byKey(const ValueKey('voice-live-voice-speed')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('voice-live-models')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('voice-live-voice-settings')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('voice-live-voice-af_bella')));
      await tester.pump();
      expect(store.voiceSessionSettings('fake-session')!.voice, 'af_bella');
      tester
          .widget<Slider>(find.byKey(const ValueKey('voice-live-voice-speed')))
          .onChanged!(1.5);
      await tester.pump();
      expect(store.voiceSessionSettings('fake-session')!.voiceSpeed, 1.5);
      expect(
        find.byKey(const ValueKey('voice-live-voice-reset')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('voice-live-voice-reset')));
      await tester.pump();
      expect(store.voiceSessionSettings('fake-session'), isNull);
    },
  );
}
