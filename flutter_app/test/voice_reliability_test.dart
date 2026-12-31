// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeAsr implements AsrApi {
  int starts = 0;
  int stops = 0;

  @override
  Future<bool> get isAvailable async => true;

  @override
  Future<bool> requestAccess() async => true;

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

  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) async => text;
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
  final deltas = StreamController<String>.broadcast();
  final completes = StreamController<void>.broadcast();

  @override
  Stream<String> get assistantTextDeltas => deltas.stream;

  @override
  Stream<void> get assistantTurnCompletes => completes.stream;

  @override
  void steerUserText(String text) => steered.add(text);

  @override
  Future<void> steerUserAudio(
    Uint8List audioBytes, {
    required String filename,
    required String mimeType,
  }) async {}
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

final class _FakeScorer implements TurnEndScorer {
  _FakeScorer(this.value);
  final double value;

  @override
  Future<void> init() async {}

  @override
  void reset() {}

  @override
  Future<double> probability(Uint8List pcm16) async => value;
}

final class _BrokenScorer implements TurnEndScorer {
  @override
  Future<void> init() async => throw StateError('model asset missing');

  @override
  void reset() {}

  @override
  Future<double> probability(Uint8List pcm16) async =>
      throw StateError('model asset missing');
}

VoiceLiveService _service({
  required _FakeAsr asr,
  required _FakeStt stt,
  required _FakeTts tts,
  required _FakeSink sink,
  required _FakeChat chat,
  TurnEndScorer? smartTurn,
  VoiceActivityScorer? vad,
}) => VoiceLiveService(
  asr: asr,
  stt: stt,
  tts: tts,
  sink: sink,
  chat: chat,
  smartTurnScorer: smartTurn,
  vadScorer: vad,
);

void main() {
  test('C1 — the smart-turn scorer is wired into the live turn controller',
      () async {
    final sink = _FakeSink();
    final service = _service(
      asr: _FakeAsr(),
      stt: _FakeStt(),
      tts: _FakeTts(),
      sink: sink,
      chat: _FakeChat(),
      smartTurn: _FakeScorer(0.9),
    );
    await service.start();
    final controller = service.turnController;
    expect(controller, isNotNull);
    expect(controller!.smartTurnActive, isTrue);
    // Nothing gated before a pause is scored; the heuristic timeline stays.
    expect(controller.outputGated, isFalse);
    await service.stop();
    service.dispose();
  });

  test('C1 — a failing scorer falls back to the heuristic (E1)', () async {
    final service = _service(
      asr: _FakeAsr(),
      stt: _FakeStt(),
      tts: _FakeTts(),
      sink: _FakeSink(),
      chat: _FakeChat(),
      smartTurn: _BrokenScorer(),
    );
    await service.start();
    await Future<void>.delayed(Duration.zero);
    final controller = service.turnController;
    expect(controller, isNotNull);
    expect(
      controller!.smartTurnActive,
      isFalse,
      reason: 'a missing model asset must degrade to the silence heuristic',
    );
    expect(service.error, isNull, reason: 'the call never fails on the model');
    await service.stop();
    service.dispose();
  });

  test('C3 — a finished turn surfaces its latency record', () async {
    final asr = _FakeAsr();
    final stt = _FakeStt();
    final tts = _FakeTts();
    final sink = _FakeSink();
    final chat = _FakeChat();
    final service = _service(
      asr: asr,
      stt: stt,
      tts: tts,
      sink: sink,
      chat: chat,
    );
    await service.start();
    await service.onMicTap();
    await Future<void>.delayed(Duration.zero);
    chat.deltas.add('Hi there.');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    chat.completes.add(null);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    final record = service.lastTurnLatency;
    expect(record, isNotNull);
    expect(record!.speechToAudioMs, isNotNull);
    expect(record.logLine, contains('voice_latency'));
    await service.stop();
    service.dispose();
  });

  test('C4 — the interim transcript is the progressive fixed+active text',
      () async {
    final asr = _FakeAsr();
    final stt = _FakeStt();
    final tts = _FakeTts();
    final sink = _FakeSink();
    final chat = _FakeChat();
    final service = _service(
      asr: asr,
      stt: stt,
      tts: tts,
      sink: sink,
      chat: chat,
    );
    await service.start();
    // Auto-listen opened the take: partials arrive while it records.
    expect(service.isRecording, isTrue);
    service.debugReceiveLivePartial('Привет мир');
    expect(service.transcript, 'Привет мир');
    service.debugReceiveLivePartial('Привет мир, как дела');
    expect(service.transcript, 'Привет мир, как дела');
    expect(
      service.transcript,
      '${service.transcriptFixed}${service.transcriptActive}',
    );
    await service.stop();
    service.dispose();
  });

  test('C6 — the residual echo gate keeps our playback out of the VAD',
      () async {
    final asr = _FakeAsr();
    final stt = _FakeStt();
    final tts = _FakeTts();
    final sink = _FakeSink()..gate = Completer<void>();
    final chat = _FakeChat();
    final service = _service(
      asr: asr,
      stt: stt,
      tts: tts,
      sink: sink,
      chat: chat,
      vad: _LoudVad(),
    );
    await service.start();
    await service.onMicTap();
    await Future<void>.delayed(Duration.zero);
    chat.deltas.add('Сейчас выполню команду.');
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(service.state, VoiceTurnState.speaking);
    await Future<void>.delayed(const Duration(milliseconds: 300));

    // A loud frame (a perfect VAD hit) that is byte-identical to what we are
    // playing: it must be suppressed as residual echo, not open a barge-in.
    final pcm = Uint8List(1024);
    final data = ByteData.sublistView(pcm);
    for (var i = 0; i < 512; i++) {
      data.setInt16(i * 2, 12000, Endian.little);
    }
    // Make it tonal so it correlates with the reference below.
    for (var i = 0; i < 512; i++) {
      final v = (16000 * (i % 4 < 2 ? 1 : -1) * (i % 8 < 4 ? 1 : -1));
      data.setInt16(i * 2, v, Endian.little);
    }
    service.echoGate.noteReference(pcm);
    final clearsBefore = sink.cleared;
    await service.debugFeedVadPcm(pcm);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(service.echoGate.suppressedFrames, greaterThan(0));
    expect(
      sink.cleared,
      clearsBefore,
      reason: 'our own playback must not barge in on itself',
    );
    expect(service.state, VoiceTurnState.speaking);
    sink.gate!.complete();
    await service.stop();
    service.dispose();
  });

  test('C6 — web capture asks for echoCancellation/NS/AGC', () {
    const wanted = voiceCallCaptureConstraints;
    expect(wanted.echoCancellation, isTrue);
    expect(wanted.noiseSuppression, isTrue);
    expect(wanted.autoGainControl, isTrue);
    expect(wanted.toJson()['echoCancellation'], isTrue);
    // The web recorder is web-only code (it cannot compile in the VM), so the
    // platform guard checks the source it actually requests.
    final source = File(
      '../packages/fa_voice_app/lib/src/web_media/microphone_recorder_web.dart',
    ).readAsStringSync();
    expect(source, contains('echoCancellation:'));
    expect(source, contains('noiseSuppression:'));
    expect(source, contains('autoGainControl:'));
    expect(source, contains('voiceIsolation'));
    expect(source, contains('voiceCallCaptureConstraints'));
    expect(source, isNot(contains('audio: true.toJS')));
  });
}
