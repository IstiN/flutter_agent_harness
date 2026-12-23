// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:fa/voice/voice_agents_hub.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _BusyAsr implements AsrApi {
  bool active = false;

  @override
  Future<bool> get isAvailable async => true;
  @override
  Future<bool> requestAccess() async => true;
  @override
  Future<void> startRecording() async {
    if (active) {
      throw Exception('busy, a recording is already in progress');
    }
    active = true;
  }

  @override
  Future<AsrRecording> stopRecording() async {
    active = false;
    return (path: '/tmp/u.wav', durationMs: 1000, sampleRate: 16000);
  }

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
  @override
  Stream<String> get assistantTextDeltas => const Stream<String>.empty();
  @override
  Stream<void> get assistantTurnCompletes => const Stream<void>.empty();
  @override
  void steerUserText(String text) {}
}

AgentService _agentService(ExecutionEnv env, String sessionId) => AgentService(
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
  config: AgentConfig(
    providerKind: 'test',
    modelId: 'test-model',
    baseUrl: 'https://example.com',
    apiKey: '',
  ),
)..sessionId = sessionId;

void main() {
  test(
    'two live voice agents never race the microphone; selection transfers it',
    () async {
      final env = MemoryExecutionEnv();
      final asr = _BusyAsr();
      final agentA = _agentService(env, 'sess-a');
      final agentB = _agentService(env, 'sess-b');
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
      final hub = VoiceAgentsHub();
      addTearDown(() async {
        hub.detach();
        await liveA.stop();
        await liveB.stop();
        liveA.dispose();
        liveB.dispose();
        agentA.dispose();
        agentB.dispose();
      });
      hub.register(
        sessionId: 'sess-a',
        title: 'A',
        service: liveA,
        agentService: agentA,
      );
      hub.register(
        sessionId: 'sess-b',
        title: 'B',
        service: liveB,
        agentService: agentB,
      );
      await liveA.start();
      await liveB.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(liveA.error, isNull);
      expect(liveB.error, isNull);
      expect(liveA.isRecording, isTrue);
      expect(liveB.isRecording, isFalse);
      expect(liveB.micSuspended, isTrue);
      expect(asr.active, isTrue);

      hub.select('sess-b');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(liveA.error, isNull);
      expect(liveB.error, isNull);
      expect(liveA.micSuspended, isTrue);
      expect(liveB.micSuspended, isFalse);
      expect(liveA.isRecording, isFalse);
      expect(liveB.isRecording, isTrue);
      expect(asr.active, isTrue);
    },
  );
}
