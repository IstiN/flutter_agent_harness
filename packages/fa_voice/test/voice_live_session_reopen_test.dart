import 'dart:async';
import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

import 'test_audio.dart';

Future<void> _flush() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

final class _FakeScorer implements TurnEndScorer {
  _FakeScorer(this.value);

  double value;

  @override
  Future<void> init() async {}

  @override
  void reset() {}

  @override
  Future<double> probability(Uint8List pcm16) async => value;
}

final class _Source implements VoiceAudioSource {
  final controller = StreamController<VoiceAudioFrame>.broadcast(sync: true);

  @override
  Stream<VoiceAudioFrame> get frames => controller.stream;

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {}

  Future<void> frames_(Iterable<(Uint8List, int)> items) async {
    for (final (pcm, ms) in items) {
      controller.add(
        VoiceAudioFrame(pcm, timestamp: Duration(milliseconds: ms)),
      );
      await _flush();
    }
  }

  Future<void> close() => controller.close();
}

final class _Sink implements VoiceAudioSink {
  final played = <Uint8List>[];
  var clears = 0;

  @override
  Future<void> play(Uint8List pcm16) async => played.add(pcm16);

  @override
  Future<void> clear() async => clears++;
}

final class _Stt implements VoiceSttClient {
  final calls = <Uint8List>[];

  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) async {
    calls.add(wav);
    return 'turn ${calls.length}';
  }
}

final class _Tts implements VoiceTtsClient {
  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) =>
      const Stream<Uint8List>.empty();
}

final class _Chat implements VoiceChatBridge, VoiceChatInterrupt {
  final steered = <String>[];
  final deltas = StreamController<String>();
  final completes = StreamController<void>.broadcast(sync: true);
  var aborted = 0;

  @override
  Stream<String> get assistantTextDeltas => deltas.stream;

  @override
  Stream<void> get assistantTurnCompletes => completes.stream;

  @override
  void steerUserText(String text) => steered.add(text);

  @override
  void interruptAssistant() => aborted++;
}

List<(Uint8List, int)> _speech(int fromMs, int toMs) => [
  for (var t = fromMs; t <= toMs; t += 20) (speechFrame(), t),
];

List<(Uint8List, int)> _silence(int fromMs, int toMs) => [
  for (var t = fromMs; t <= toMs; t += 20) (silenceFrame(), t),
];

void main() {
  late _Source source;
  late _Sink sink;
  late _Stt stt;
  late _Tts tts;
  late _Chat chat;

  setUp(() {
    source = _Source();
    sink = _Sink();
    stt = _Stt();
    tts = _Tts();
    chat = _Chat();
  });

  tearDown(() async {
    await source.close();
    await chat.deltas.close();
  });

  VoiceLiveSession makeSession(TurnEndScorer scorer) => VoiceLiveSession(
    source: source,
    sink: sink,
    stt: stt,
    tts: tts,
    chat: chat,
    turnController: VoiceTurnController(
      endOfTurn: EndOfTurnDetector(scorer: scorer),
    ),
  );

  test(
    'resumed speech reopens the turn and discards the speculative work',
    () async {
      final session = makeSession(_FakeScorer(0.9));
      final events = <VoiceLiveEvent>[];
      session.events.listen(events.add);
      await session.start();
      await source.frames_(_speech(0, 400));
      // 600 ms pause + async score → the turn soft-ends at ~1020 ms.
      await source.frames_(_silence(420, 1040));
      expect(stt.calls, hasLength(1), reason: 'speculative STT started');
      expect(chat.steered, ['turn 1']);
      expect(session.turn.phase, VoiceTurnPhase.softEnded);
      // Speech resumes inside the 800 ms reopen window.
      await source.frames_(_speech(1060, 1300));
      expect(session.turn.phase, VoiceTurnPhase.listening);
      expect(
        events.whereType<VoiceLiveBargeInEvent>(),
        isEmpty,
        reason: 'a reopen is not a barge-in',
      );
      expect(chat.aborted, 0);
      expect(sink.played, isEmpty);
      // The same turn commits again, now carrying the whole utterance.
      await source.frames_(_silence(1320, 2000));
      expect(stt.calls, hasLength(2));
      expect(
        stt.calls.last.length,
        greaterThan(stt.calls.first.length),
        reason: 'the reopened turn keeps the audio captured before the reopen',
      );
      expect(chat.steered, ['turn 1', 'turn 2']);
      await session.stop();
      await session.dispose();
    },
  );

  test('without a scorer the same speech is a plain barge-in (REG)', () async {
    final session = VoiceLiveSession(
      source: source,
      sink: sink,
      stt: stt,
      tts: tts,
      chat: chat,
    );
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    await session.start();
    await source.frames_(_speech(0, 400));
    await source.frames_(_silence(420, 1900));
    expect(stt.calls, hasLength(1));
    expect(session.turn.phase, VoiceTurnPhase.answering);
    await source.frames_(_speech(1920, 2150));
    expect(events.whereType<VoiceLiveBargeInEvent>(), hasLength(1));
    expect(chat.aborted, 1);
    await session.stop();
    await session.dispose();
  });
}
