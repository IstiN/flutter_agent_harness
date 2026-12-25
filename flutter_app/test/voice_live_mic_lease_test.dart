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
  Completer<void>? gate;

  @override
  Future<void> play(Uint8List pcm16) async {
    final g = gate;
    if (g != null) await g.future;
  }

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
  Stream<Uint8List> synthesize(String text, {String? voice}) async* {
    yield Uint8List.fromList([9, 8]);
  }
}

final class _FakeChat implements VoiceChatBridge {
  final deltas = StreamController<String>.broadcast();
  final steered = <String>[];

  @override
  Stream<String> get assistantTextDeltas => deltas.stream;
  @override
  Stream<void> get assistantTurnCompletes => const Stream<void>.empty();
  @override
  void steerUserText(String text) {
    steered.add(text);
  }

  Future<void> dispose() => deltas.close();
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
    'shared microphone broadcasts user input to every active agent',
    () async {
      final env = MemoryExecutionEnv();
      final asr = _BusyAsr();
      final agentA = _agentService(env, 'sess-a');
      final agentB = _agentService(env, 'sess-b');
      final chatA = _FakeChat();
      final chatB = _FakeChat();
      final sinkA = _FakeSink()..gate = Completer<void>();
      final liveA = VoiceLiveService(
        service: agentA,
        asr: asr,
        stt: _FakeStt(),
        tts: _FakeTts(),
        sink: sinkA,
        chat: chatA,
      );
      final liveB = VoiceLiveService(
        service: agentB,
        asr: asr,
        stt: _FakeStt(),
        tts: _FakeTts(),
        sink: _FakeSink(),
        chat: chatB,
      );
      final hub = VoiceAgentsHub();
      addTearDown(() async {
        hub.detach();
        sinkA.gate?.complete();
        await liveA.stop();
        await liveB.stop();
        liveA.dispose();
        liveB.dispose();
        await chatA.dispose();
        await chatB.dispose();
        agentA.dispose();
        agentB.dispose();
      });
      hub.register(
        sessionId: 'sess-a',
        title: 'A',
        folder: 'dmtools',
        service: liveA,
        agentService: agentA,
      );
      hub.register(
        sessionId: 'sess-b',
        title: 'B',
        service: liveB,
        agentService: agentB,
      );
      // Both agents start: no native-recorder race; one owns the mic and the
      // other waits as a listener instead of erroring with `busy`.
      await liveA.start();
      await liveB.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(liveA.error, isNull);
      expect(liveB.error, isNull);
      expect(liveA.isRecording, isTrue);
      expect(liveB.isRecording, isFalse);
      expect(liveA.micSuspended, isFalse);
      expect(liveB.micSuspended, isFalse);
      expect(asr.active, isTrue);

      // A finishes its listening take; the lease releases and B starts
      // listening — including while A is thinking/speaking.
      await liveA.onMicTap();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(liveA.error, isNull);
      expect(liveB.error, isNull);
      expect(liveA.isRecording, isFalse);
      // The shared transcript cancels the other agent's duplicate take and
      // flips both agents to thinking together.
      expect(liveB.isRecording, isFalse);
      expect(liveA.state, VoiceTurnState.thinking);
      expect(liveB.state, VoiceTurnState.thinking);

      chatA.deltas.add('Hi from A.');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(liveA.state, VoiceTurnState.speaking);
      expect(liveA.isRecording, isFalse);
      expect(liveB.error, isNull);
      // The shared microphone broadcasts the captured user utterance to
      // every active agent (B got the same 'hello'), while A's spoken reply
      // is still buffered as a peer turn until A finishes speaking.
      expect(chatB.steered.any((t) => t.contains('hello')), isTrue);
      // The shared room has no per-agent envelope: both see the raw user
      // utterance and the source label is the shared-mic `[voice from user]`
      // applied at the bridge; peer audio gets its own agent source label.
      expect(chatA.steered.last, 'hello');
      expect(chatB.steered.last, 'hello');
      expect(chatA.steered.join(' '), isNot(contains('→ you')));
      expect(chatB.steered.join(' '), isNot(contains('voice room:')));

      // Manual pause/resume toggles cleanly and restores speaking state.
      await liveA.pausePlayback();
      expect(liveA.playbackPaused, isTrue);
      expect(liveA.error, isNull);
      await liveA.resumePlayback();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(liveA.playbackPaused, isFalse);
      expect(liveA.state, VoiceTurnState.speaking);
      expect(liveA.error, isNull);

      // Mute all / unmute all covers every active agent.
      hub.toggleMuteAll();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(liveA.muted, isTrue);
      expect(liveB.muted, isTrue);
      expect(liveA.isRecording, isFalse);
      expect(liveB.isRecording, isFalse);
      expect(liveA.error, isNull);
      expect(liveB.error, isNull);
      expect(hub.allActiveMuted, isTrue);
      hub.toggleMuteAll();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(liveA.muted, isFalse);
      expect(liveB.muted, isFalse);
      expect(hub.allActiveMuted, isFalse);
      expect(liveA.error, isNull);
      expect(liveB.error, isNull);

      // A's playback drains and its turn settles back to listening.
      sinkA.gate?.complete();
      sinkA.gate = null;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(liveA.state, VoiceTurnState.listening);
      chatB.deltas.add('B reply.');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(liveB.error, isNull);
      expect(chatB.steered.any((t) => t.contains('hello')), isTrue);
    },
  );
}
