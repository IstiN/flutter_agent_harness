// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeAsr implements AsrApi {
  bool granted = true;
  int starts = 0;
  int stops = 0;

  @override
  Future<bool> get isAvailable async => true;

  @override
  Future<bool> requestAccess() async => granted;

  @override
  Future<void> startRecording() async => starts++;

  @override
  Future<AsrRecording> stopRecording() async {
    stops++;
    return (path: '/tmp/u.wav', durationMs: 1000, sampleRate: 16000);
  }

  @override
  Future<Uint8List> readRecording(String path) async =>
      Uint8List.fromList([1, 2, 3]);
}

final class _FakeStt implements VoiceSttClient {
  String text = 'hello';
  int calls = 0;

  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) async {
    calls++;
    return text;
  }
}

final class _FakeTts implements VoiceTtsClient {
  final chunks = <String>[];

  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) async* {
    chunks.add(text);
    yield Uint8List.fromList([9, 8]);
  }
}

final class _FakeSink implements VoiceAudioSink {
  final played = <Uint8List>[];
  int cleared = 0;
  Completer<void>? gate;

  @override
  Future<void> play(Uint8List pcm16) async {
    final g = gate;
    if (g != null) await g.future;
    played.add(pcm16);
  }

  @override
  Future<void> clear() async => cleared++;
}

final class _FakeChat implements VoiceChatBridge, VoiceAudioChatBridge {
  final steered = <String>[];
  final audio = <(Uint8List, String, String)>[];
  final deltas = StreamController<String>.broadcast();

  @override
  Stream<String> get assistantTextDeltas => deltas.stream;

  @override
  Stream<void> get assistantTurnCompletes => const Stream<void>.empty();

  @override
  void steerUserText(String text) => steered.add(text);

  @override
  Future<void> steerUserAudio(
    Uint8List audioBytes, {
    required String filename,
    required String mimeType,
  }) async {
    audio.add((audioBytes, filename, mimeType));
  }
}

void main() {
  test('starts, records a turn, steers, speaks and stops', () async {
    final asr = _FakeAsr();
    final stt = _FakeStt();
    final tts = _FakeTts();
    final sink = _FakeSink();
    final chat = _FakeChat();
    final service = VoiceLiveService(
      asr: asr,
      stt: stt,
      tts: tts,
      sink: sink,
      chat: chat,
    );
    await service.start();
    expect(service.isActive, isTrue);
    expect(service.isRecording, isTrue);
    expect(service.state, VoiceTurnState.listening);
    expect(asr.starts, 1);

    await service.onMicTap();
    await Future<void>.delayed(Duration.zero);
    expect(stt.calls, 1);
    expect(chat.steered, ['hello']);
    expect(service.transcript, 'hello');

    chat.deltas.add('Hi there.');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(service.assistantText, 'Hi there.');
    expect(tts.chunks, ['Hi there.']);
    expect(sink.played, isNotEmpty);

    await service.stop();
    expect(service.isActive, isFalse);
    expect(service.state, VoiceTurnState.idle);
    expect(sink.cleared, greaterThanOrEqualTo(1));
    service.dispose();
  });

  test(
    'mic tap during speaking interrupts playback and records again',
    () async {
      final asr = _FakeAsr();
      final stt = _FakeStt();
      final tts = _FakeTts();
      final sink = _FakeSink();
      final chat = _FakeChat();
      final service = VoiceLiveService(
        asr: asr,
        stt: stt,
        tts: tts,
        sink: sink,
        chat: chat,
      );
      await service.start();
      await service.onMicTap();
      await Future<void>.delayed(Duration.zero);
      sink.gate = Completer<void>();
      chat.deltas.add('Hi there.');
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(service.state, VoiceTurnState.speaking);
      final clearsBefore = sink.cleared;
      await service.onMicTap();
      await Future<void>.delayed(Duration.zero);
      expect(sink.cleared, greaterThan(clearsBefore));
      expect(service.isRecording, isTrue);
      expect(service.state, VoiceTurnState.listening);
      expect(asr.starts, 2);
      sink.gate!.complete();
      await Future<void>.delayed(Duration.zero);
      await service.stop();
      service.dispose();
    },
  );

  test(
    'interruption context reports the playback second (elapsed_ms)',
    () async {
      final asr = _FakeAsr();
      final stt = _FakeStt();
      final tts = _FakeTts();
      final sink = _FakeSink();
      final chat = _FakeChat();
      final service = VoiceLiveService(
        asr: asr,
        stt: stt,
        tts: tts,
        sink: sink,
        chat: chat,
      );
      await service.start();
      await service.onMicTap();
      await Future<void>.delayed(Duration.zero);
      sink.gate = Completer<void>();
      chat.deltas.add('Hi there.');
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(service.state, VoiceTurnState.speaking);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await service.onMicTap();
      await Future<void>.delayed(Duration.zero);
      stt.text = 'а тут теперь подробнее';
      await service.onMicTap();
      await Future<void>.delayed(Duration.zero);
      final interrupted = chat.steered.last;
      expect(interrupted, contains('[voice interruption]'));
      expect(interrupted, contains('of playback'));
      expect(interrupted, contains('elapsed_ms='));
      expect(interrupted, contains('while you were saying'));
      // The interrupting utterance itself MUST follow the interruption
      // context (it is the [user utterance] block in the same message).
      expect(interrupted, contains('[user utterance]'));
      expect(interrupted, contains('а тут теперь подробнее'));
      sink.gate!.complete();
      await service.stop();
      service.dispose();
    },
  );

  test('auto-listens again after the agent finished speaking', () async {
    final asr = _FakeAsr();
    final stt = _FakeStt();
    final tts = _FakeTts();
    final sink = _FakeSink();
    final chat = _FakeChat();
    final service = VoiceLiveService(
      asr: asr,
      stt: stt,
      tts: tts,
      sink: sink,
      chat: chat,
    );
    await service.start();
    expect(asr.starts, 1);
    await service.onMicTap();
    await Future<void>.delayed(Duration.zero);
    chat.deltas.add('Hi there.');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(tts.chunks, ['Hi there.']);
    await Future<void>.delayed(const Duration(milliseconds: 220));
    expect(asr.starts, 2);
    await service.stop();
    service.dispose();
  });

  test('denied microphone surfaces an inline error', () async {
    final asr = _FakeAsr()..granted = false;
    final service = VoiceLiveService(
      asr: asr,
      stt: _FakeStt(),
      tts: _FakeTts(),
      sink: _FakeSink(),
      chat: _FakeChat(),
    );
    await service.start();
    expect(service.error, contains('Microphone access was denied'));
    await service.stop();
    service.dispose();
  });

  test('missing chat service reports an error instead of throwing', () async {
    final service = VoiceLiveService(asr: _FakeAsr());
    await service.start();
    expect(service.error, contains('No active chat service'));
    expect(service.isActive, isFalse);
    service.dispose();
  });

  test('mute toggles and caps a recording turn', () async {
    final asr = _FakeAsr();
    final service = VoiceLiveService(
      asr: asr,
      stt: _FakeStt(),
      tts: _FakeTts(),
      sink: _FakeSink(),
      chat: _FakeChat(),
    );
    await service.start();
    service.toggleMute();
    expect(service.muted, isTrue);
    expect(asr.stops, 1);
    service.toggleMute();
    expect(service.muted, isFalse);
    await service.stop();
    service.dispose();
  });
  test('auto-stops the take after a pause in the mic level', () async {
    final asr = _LevelAsr()..level = 0.9;
    final stt = _FakeStt();
    final tts = _FakeTts();
    final sink = _FakeSink();
    final chat = _FakeChat();
    final service = VoiceLiveService(
      asr: asr,
      stt: stt,
      tts: tts,
      sink: sink,
      chat: chat,
      pauseDetector: VoicePauseDetector(
        speechThreshold: 0.25,
        minSpeech: const Duration(milliseconds: 1),
        silence: const Duration(milliseconds: 1),
      ),
      levelPollInterval: const Duration(milliseconds: 10),
    );
    await service.start();
    expect(service.isRecording, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    asr.level = 0;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(service.isRecording, isFalse);
    expect(asr.stops, 1);
    expect(stt.calls, 1);
    expect(chat.steered, ['hello']);
    await service.stop();
    service.dispose();
  });
  test('mic level poll advances the listening waveform phase', () async {
    final asr = _LevelAsr()..level = 0.6;
    final service = VoiceLiveService(
      asr: asr,
      stt: _FakeStt(),
      tts: _FakeTts(),
      sink: _FakeSink(),
      chat: _FakeChat(),
      levelPollInterval: const Duration(milliseconds: 10),
    );
    await service.start();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(service.meterLevel, closeTo(0.6, 0.001));
    expect(service.wavePhase, greaterThan(0));
    await service.stop();
    service.dispose();
  });
  test('transcription same as main sends recorded audio directly', () async {
    final asr = _FakeAsr();
    final stt = _FakeStt();
    final tts = _FakeTts();
    final sink = _FakeSink();
    final chat = _FakeChat();
    final service = VoiceLiveService(
      asr: asr,
      stt: stt,
      tts: tts,
      sink: sink,
      chat: chat,
      directAudioInput: true,
    );
    await service.start();
    await service.onMicTap();
    await Future<void>.delayed(Duration.zero);
    expect(stt.calls, 0);
    expect(chat.steered, isEmpty);
    expect(chat.audio, hasLength(1));
    expect(chat.audio.single.$2, 'u.wav');
    expect(chat.audio.single.$3, 'audio/wav');
    chat.deltas.add('Принял.');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(tts.chunks, ['Принял.']);
    await service.stop();
    service.dispose();
  });
  test('assistant end-call marker stops the live voice session', () async {
    final chat = _FakeChat();
    final service = VoiceLiveService(
      asr: _FakeAsr(),
      stt: _FakeStt(),
      tts: _FakeTts(),
      sink: _FakeSink(),
      chat: chat,
      directAudioInput: true,
    );
    await service.start();
    await service.onMicTap();
    await Future<void>.delayed(Duration.zero);
    expect(service.isActive, isTrue);
    chat.deltas.add('До связи [[END_VOICE_CALL]]');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(service.isActive, isFalse);
    expect(service.state, VoiceTurnState.idle);
    service.dispose();
  });

  test('overlapping start and toggle begin the voice session only once', () async {
    final asr = _FakeAsr();
    final service = VoiceLiveService(
      asr: asr,
      stt: _FakeStt(),
      tts: _FakeTts(),
      sink: _FakeSink(),
      chat: _FakeChat(),
    );
    final first = service.start();
    final second = service.start();
    final third = service.toggle();
    await Future.wait([first, second, third]);
    expect(service.isActive, isTrue);
    expect(asr.starts, 1);
    await service.stop();
    service.dispose();
  });



  test('barge-in speech heard by VAD is kept when playback ends before STT partial', () async {
    final asr = _FakeAsr();
    final stt = _FakeStt()..text = 'повтори ещё раз';
    final tts = _FakeTts();
    final sink = _FakeSink()..gate = Completer<void>();
    final chat = _FakeChat();
    final service = VoiceLiveService(
      asr: asr,
      stt: stt,
      tts: tts,
      sink: sink,
      chat: chat,
      vadScorer: _LoudVad(),
    );
    await service.start();
    await service.onMicTap();
    await Future<void>.delayed(Duration.zero);
    chat.deltas.add('Сейчас выполню команду.');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(service.state, VoiceTurnState.speaking);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(service.isRecording, isTrue);

    final pcm = Uint8List(1024);
    final data = ByteData.sublistView(pcm);
    for (var i = 0; i < 512; i++) {
      data.setInt16(i * 2, 12000, Endian.little);
    }
    for (var i = 0; i < 1; i++) {
      await service.debugFeedVadPcm(pcm);
    }

    sink.gate!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    // The utterance reached the model (barge-in speech is never dropped).
    expect(chat.steered.last, contains('повтори ещё раз'));
    // C5: the reply finished playing before the interruption landed, so there
    // is no unheard remainder to describe — the decorator is omitted.
    expect(service.playedTruncation?.fullyPlayed, isTrue);
    expect(chat.steered.where((t) => t.contains('[voice interruption]')), isEmpty);
    await service.stop();
    service.dispose();
  });

  test('auto-listen still starts after speech drains even while host agent is streaming a tool call', () async {
    final asr = _FakeAsr();
    final stt = _FakeStt()..text = 'алло ты меня слышишь';
    final tts = _FakeTts();
    final sink = _FakeSink()..gate = Completer<void>();
    final chat = _FakeChat();
    final service = VoiceLiveService(
      asr: asr,
      stt: stt,
      tts: tts,
      sink: sink,
      chat: chat,
    );
    await service.start();
    final startsBefore = asr.starts;
    // Submit first turn and speak a short preamble ("Секунду.").
    await service.onMicTap();
    await Future<void>.delayed(Duration.zero);
    chat.deltas.add('Секунду.');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(service.state, VoiceTurnState.speaking);

    // Finish playback ("stream drain") -> state returns to listening.
    sink.gate!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 220));
    expect(service.state, VoiceTurnState.listening);
    expect(service.isRecording, isTrue);
    expect(asr.starts, greaterThan(startsBefore));

    await service.stop();
    service.dispose();
  });

  test(
    'preserves active user transcript and recording when assistant starts speaking',
    () async {
      final asr = _FakeAsr();
      final stt = _FakeStt()..text = 'проверь пожалуйста файл и скажи итог';
      final tts = _FakeTts();
      final sink = _FakeSink()..gate = Completer<void>();
      final chat = _FakeChat();
      final service = VoiceLiveService(
        asr: asr,
        stt: stt,
        tts: tts,
        sink: sink,
        chat: chat,
      );
      await service.start();
      expect(service.isRecording, isTrue);

      // User has started speaking: live STT emitted a partial transcript.
      service.debugReceiveLivePartial('проверь пожалуйста');
      expect(service.transcript, 'проверь пожалуйста');

      // Assistant unexpectedly starts speaking (e.g. from background handoff /
      // inbox message): must NOT wipe the user's transcript or kill recording.
      chat.deltas.add('Фоновая задача завершилась.');
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(service.state, VoiceTurnState.speaking);
      expect(service.isRecording, isTrue);
      expect(service.transcript, 'проверь пожалуйста');

      // User continues speaking and finishes the utterance.
      service.debugReceiveLivePartial('проверь пожалуйста файл и скажи итог');
      expect(service.transcript, 'проверь пожалуйста файл и скажи итог');
      await service.onMicTap();
      await Future<void>.delayed(Duration.zero);
      expect(
        chat.steered.any((t) => t.contains('проверь пожалуйста файл и скажи итог')),
        isTrue,
      );

      sink.gate!.complete();
      await service.stop();
      service.dispose();
    },
  );

  test(
    'stop() records voice call immediately even when archive chain is stalled and targets originating session after session switch',
    () async {
      final env = MemoryExecutionEnv(cwd: '/');
      final appService = AgentService(
        agent: Agent(
          model: Model(
            id: 'test-model',
            api: 'test-api',
            provider: 'test',
            baseUrl: 'https://example.com',
            contextWindow: 128000,
            maxTokens: 4096,
          ),
          systemPrompt: 'test',
          streamFunction: (model, context, {cancelToken}) {
            final stream = AssistantMessageEventStream();
            stream.push(
              DoneEvent(
                reason: StopReason.stop,
                message: AssistantMessage(
                  content: const [TextContent(text: 'Привет, всё готово.')],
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
      );
      final originSession = await appService.repo.create(
        JsonlSessionCreateOptions(cwd: '/'),
      );
      final originId = (await originSession.getMetadata()).id;
      final otherSession = await appService.repo.create(
        JsonlSessionCreateOptions(cwd: '/'),
      );
      final otherId = (await otherSession.getMetadata()).id;
      appService.session = originSession;
      appService.sessionId = originId;

      final live = VoiceLiveService(
        service: appService,
        asr: _FakeAsr(),
        stt: _FakeStt()..text = 'проверь статус сборки',
        tts: _FakeTts(),
        sink: _FakeSink(),
        archiveFlushTimeout: const Duration(milliseconds: 50),
      );
      await live.start();
      await live.onMicTap();
      await Future<void>.delayed(const Duration(milliseconds: 1100));

      // Queue a stalled archive task (simulating a 6-minute archive backlog).
      final stalledArchive = Completer<void>();
      live.debugQueueArchiveTask(() => stalledArchive.future);

      // Switch active session away from the originating session before stop().
      appService.session = otherSession;
      appService.sessionId = otherId;
      appService.messages.clear();

      final stopWatch = Stopwatch()..start();
      await live.stop();
      stopWatch.stop();

      // stop() must not hang on the stalled archive task.
      expect(stopWatch.elapsedMilliseconds, lessThan(1500));

      // The other (now-active) session must NOT receive the voice call card.
      expect(appService.messages, isEmpty);
      final otherRows = await appService.voiceCallRowsFromSession(otherSession);
      expect(otherRows, isEmpty);

      // The originating session MUST have the persisted voice call card.
      final reopenedOrigin = await appService.repo.open(
        await originSession.getMetadata(),
      );
      final originRows = await appService.voiceCallRowsFromSession(
        reopenedOrigin,
      );
      expect(originRows, hasLength(1));
      expect(originRows.single.content, contains('проверь статус сборки'));

      stalledArchive.complete();
      live.dispose();
      appService.dispose();
    },
  );
}

final class _LevelAsr extends _FakeAsr implements AsrLevelSource {
  double level = 0.9;

  @override
  Future<double?> recordingLevel() async => level;
}

final class _LoudVad implements VoiceActivityScorer {
  @override
  Future<void> init() async {}
  @override
  Future<double> probability(Uint8List pcm16) async => 1;
  @override
  Future<void> reset() async {}
  @override
  Future<void> dispose() async {}
}
