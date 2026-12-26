// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/voice_live_service.dart';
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
      Uint8List.fromList([1, 2, 3, 4]);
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

void main() {
  test('archives each user take and the conversation log', () async {
    final env = MemoryExecutionEnv();
    final service = AgentService(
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
          stream.push(
            DoneEvent(
              reason: StopReason.stop,
              message: AssistantMessage(
                content: const [TextContent(text: 'ok')],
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
    )..sessionId = 'sess-archive';
    final live = VoiceLiveService(
      service: service,
      asr: _FakeAsr(),
      stt: _FakeStt(),
      tts: _FakeTts(),
      sink: _FakeSink(),
      chat: _FakeChat(),
    );
    await live.start();
    await live.onMicTap();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await live.stop();

    final dir = '${env.cwd}/generated/voice/sess-archive';
    final listing = await env.listDir(dir);
    final names = (listing.valueOrNull ?? const <FileInfo>[])
        .map((entry) => entry.path.split('/').last)
        .toList();
    expect(names.where((name) => name.startsWith('user-')).length, 1);
    expect(names, contains('conversation.jsonl'));
    expect(names, contains('events.jsonl'));
    final events = await env.readBinaryFile('$dir/events.jsonl');
    final eventTypes = utf8
        .decode(events.valueOrNull ?? Uint8List(0))
        .trim()
        .split('\n')
        .map((line) => (jsonDecode(line) as Map<String, dynamic>)['event'])
        .toList();
    expect(eventTypes, contains('session_start'));
    expect(eventTypes, contains('state'));
    expect(eventTypes, contains('session_stop'));
    expect(eventTypes, contains('latency'));
    final log = await env.readBinaryFile('$dir/conversation.jsonl');
    final lines = utf8
        .decode(log.valueOrNull ?? Uint8List(0))
        .trim()
        .split('\n');
    final user = jsonDecode(lines.first) as Map<String, dynamic>;
    expect(user['role'], 'user');
    expect(user['text'], 'привет');
    expect(user['audio'], contains('user-'));
    live.dispose();
    service.dispose();
  });

  test(
    'records the history card when a call ends through the host adapter',
    () async {
      final env = MemoryExecutionEnv();
      final service = AgentService(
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
            stream.push(
              DoneEvent(
                reason: StopReason.stop,
                message: AssistantMessage(
                  content: const [TextContent(text: 'ok')],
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
      )..sessionId = 'sess-history';
      service.session = await service.repo.create(
        JsonlSessionCreateOptions(cwd: '/sessions'),
      );
      // No chat override: the app wrapper passes VoiceHostAdapter, and the
      // owned voice subagent is what supplies the end-of-call transcript.
      final live = VoiceLiveService(
        service: service,
        asr: _FakeAsr(),
        stt: _FakeStt(),
        tts: _FakeTts(),
        sink: _FakeSink(),
      );
      await live.start();
      await live.onMicTap();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await live.stop();

      final cards = service.messages.where(
        (message) => message.role == 'voiceCall',
      );
      expect(
        cards,
        isNotEmpty,
        reason:
            'ending a call of at least 1s with a transcript must record the history card',
      );
      live.dispose();
      service.dispose();
    },
  );
}
