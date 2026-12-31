import 'dart:async';
import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

import 'test_audio.dart';

Future<void> _flush() async {
  for (var i = 0; i < 25; i++) {
    await Future<void>.delayed(Duration.zero);
  }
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
  int playDelayMs = 0;

  @override
  Future<void> play(Uint8List pcm16) async {
    if (playDelayMs > 0) {
      await Future<void>.delayed(Duration(milliseconds: playDelayMs));
    }
    played.add(pcm16);
  }

  @override
  Future<void> clear() async => clears++;
}

final class _Stt implements VoiceSttClient {
  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) async => 'hello';
}

final class _Tts implements VoiceTtsClient {
  final calls = <String>[];
  final controllers = <StreamController<Uint8List>>[];
  final cancels = <int>[];

  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) {
    calls.add(text);
    final controller = StreamController<Uint8List>(
      onCancel: () => cancels.add(1),
    );
    controllers.add(controller);
    return controller.stream;
  }
}

final class _Chat implements VoiceChatBridge, VoiceChatInterrupt {
  final steered = <String>[];
  final deltas = StreamController<String>.broadcast(sync: true);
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
    await chat.completes.close();
  });

  VoiceLiveSession makeSession({
    int minInterruptionWords = 2,
    Duration maxSuspended = voiceMaxSuspended,
  }) => VoiceLiveSession(
    source: source,
    sink: sink,
    stt: stt,
    tts: tts,
    chat: chat,
    config: VoiceLiveConfig(
      minInterruptionWords: minInterruptionWords,
      maxSuspended: maxSuspended,
    ),
  );

  /// Starts a reply whose first sentence is playing when this returns.
  Future<VoiceLiveSession> startSpeaking(VoiceLiveSession session) async {
    await session.start();
    await _flush();
    chat.deltas.add('Long answer. Tail');
    await _flush();
    expect(tts.calls, ['Long answer.']);
    tts.controllers.single.add(Uint8List.fromList(List<int>.filled(320, 7)));
    await _flush();
    expect(sink.played, hasLength(1));
    expect(session.turn.state, VoiceTurnState.speaking);
    return session;
  }

  test('barge-in suspends the reply instead of cancelling it', () async {
    final session = await startSpeaking(makeSession());
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    final clearsBefore = sink.clears;

    session.interrupt();
    await _flush();
    expect(session.replySuspended, isTrue);
    expect(events.whereType<VoiceLiveReplySuspendedEvent>(), hasLength(1));
    // Generation keeps running: no abort, no TTS cancel, no mute.
    expect(chat.aborted, 0);
    expect(tts.cancels, isEmpty);
    expect(sink.clears, greaterThan(clearsBefore));

    // Audio produced while suspended is held back, never played.
    final playedBefore = sink.played.length;
    tts.controllers.single.add(Uint8List.fromList(List<int>.filled(320, 9)));
    await _flush();
    expect(sink.played, hasLength(playedBefore));
    await session.stop();
    await session.dispose();
  });

  test('a one-word "interruption" resumes the suspended reply', () async {
    final session = await startSpeaking(makeSession());
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    session.interrupt();
    await _flush();
    final playedBefore = sink.played.length;
    final held = Uint8List.fromList(List<int>.filled(320, 9));
    tts.controllers.single.add(held);
    await _flush();

    await session.submitTranscript('ага');
    await _flush();
    expect(
      chat.steered,
      isEmpty,
      reason: 'a false interruption never reaches the model',
    );
    expect(events.whereType<VoiceLiveReplyResumedEvent>(), hasLength(1));
    expect(session.replySuspended, isFalse);
    expect(chat.aborted, 0);
    // Rewind (faded) + held audio replay as the rest of the same reply.
    final played = sink.played.sublist(playedBefore);
    expect(played, hasLength(2));
    expect(played.last, held);
    expect(played.first, isNot(equals(sink.played.first)),
        reason: 'the rewind is faded in, not a byte copy');
    expect(played.first.length, lessThanOrEqualTo(600 * 16 * 2));
    await session.stop();
    await session.dispose();
  });

  test('a barge-in during the held-audio replay keeps the un-played tail',
      () async {
    final session = await startSpeaking(makeSession());
    session.interrupt();
    await _flush();
    final held = Uint8List.fromList(List<int>.filled(6400, 9));
    tts.controllers.single.add(held);
    await _flush();

    // Resume with a slow sink so the held audio replays in slices.
    sink.playDelayMs = 30;
    await session.submitTranscript('ага');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    session.interrupt();
    await _flush();
    expect(session.replySuspended, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await _flush();

    // The next false interruption must replay the un-played tail, not skip it.
    final mark = sink.played.length;
    sink.playDelayMs = 0;
    await session.submitTranscript('ага');
    await _flush();
    final replayedNineBytes = sink.played
        .skip(mark)
        .expand((c) => c)
        .where((b) => b == 9)
        .length;
    expect(
      replayedNineBytes,
      greaterThan(0),
      reason: 'the held-audio tail must survive a barge-in mid-replay',
    );
    await session.stop();
    await session.dispose();
  });

  test('a real interruption drops the suspended reply as before', () async {
    final session = await startSpeaking(makeSession());
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    session.interrupt();
    await _flush();
    expect(session.replySuspended, isTrue);

    await session.submitTranscript('подожди секунду');
    await _flush();
    expect(session.replySuspended, isFalse);
    expect(chat.aborted, 1);
    expect(tts.cancels, isNotEmpty);
    expect(chat.steered, ['подожди секунду']);
    expect(events.whereType<VoiceLiveReplyResumedEvent>(), isEmpty);
    expect(events.whereType<VoiceLivePlayedTruncateEvent>(), hasLength(1));
    await session.stop();
    await session.dispose();
  });

  test('MAX_SUSPENDED_S releases a stuck suspension (E3)', () async {
    final session = await startSpeaking(
      makeSession(maxSuspended: const Duration(milliseconds: 40)),
    );
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    session.interrupt();
    await _flush();
    expect(session.replySuspended, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 90));
    await _flush();
    expect(session.replySuspended, isFalse);
    expect(chat.aborted, 1);
    expect(events.whereType<VoiceLivePlayedTruncateEvent>(), hasLength(1));
    expect(session.turn.state, VoiceTurnState.listening);
    await session.stop();
    await session.dispose();
  });

  test('without recovery config a barge-in cancels as before (REG)', () async {
    final session = await startSpeaking(makeSession(minInterruptionWords: 0));
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    session.interrupt();
    await _flush();
    expect(session.replySuspended, isFalse);
    expect(chat.aborted, 1);
    expect(tts.cancels, isNotEmpty);
    expect(events.whereType<VoiceLiveReplySuspendedEvent>(), isEmpty);
    expect(events.whereType<VoiceLivePlayedTruncateEvent>(), hasLength(1));
    await session.stop();
    await session.dispose();
  });

  test('a second barge-in during the resume holds the awaiting chunk',
      () async {
    final session = await startSpeaking(makeSession());
    session.interrupt();
    await _flush();
    final held = Uint8List.fromList(List<int>.filled(320, 9));
    tts.controllers.single.add(held);
    await _flush();

    // Resume the reply, but make the replayed audio slow so a new chunk
    // queues behind the resume future.
    sink.playDelayMs = 40;
    await session.submitTranscript('ага');
    final late = Uint8List.fromList(List<int>.filled(320, 11));
    tts.controllers.single.add(late);
    await _flush();

    // Second barge-in while the resume is still playing: suspend again.
    session.interrupt();
    await _flush();
    expect(session.replySuspended, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await _flush();
    // The chunk awaiting the superseded resume must be held, not played.
    bool hasLate(Iterable<Uint8List> chunks) =>
        chunks.any((c) => c.isNotEmpty && c.first == 11);
    expect(
      hasLate(sink.played),
      isFalse,
      reason: 'a chunk queued behind a superseded resume leaks over the mic',
    );

    // The next false interruption replays the parked chunk from the buffer.
    sink.playDelayMs = 0;
    await session.submitTranscript('ага');
    await _flush();
    expect(
      sink.played.any((c) => c.contains(11)),
      isTrue,
    );
    await session.stop();
    await session.dispose();
  });

  test('turn-controller barge-in suspends through the cancel listener',
      () async {
    final session = await startSpeaking(makeSession());
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    // The controller is in `speaking`: voiced frames are a barge-in.
    await source.frames_(_speech(0, 200));
    expect(events.whereType<VoiceLiveBargeInEvent>(), isNotEmpty);
    expect(session.replySuspended, isTrue);
    expect(chat.aborted, 0);
    await session.stop();
    await session.dispose();
  });
}
