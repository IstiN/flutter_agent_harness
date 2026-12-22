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

AgentService _fakeService(ExecutionEnv env) => AgentService(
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
  config: AgentConfig(
    providerKind: 'test',
    modelId: 'test-model',
    baseUrl: 'https://example.com',
    apiKey: '',
  ),
);

void main() {
  testWidgets(
    'composer voice toggle starts the session call and requests the panel',
    (tester) async {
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
      addTearDown(service.dispose);
      var panelRequests = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: ChatScreen(
            manager: manager,
            asr: asr,
            voiceLive: service,
            onVoicePanelRequest: () => panelRequests++,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('voice-live-toggle')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('voice-live-toggle')));
      await tester.pump();
      expect(panelRequests, 1);
      expect(service.isActive, isTrue);
      // The chat transcript is never pushed up by an inline voice overlay.
      expect(find.text('Listening…'), findsNothing);
      await tester.runAsync(() => service.stop());
    },
  );
}
