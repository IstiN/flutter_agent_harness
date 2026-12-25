import 'dart:async';
import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

import 'test_audio.dart';

Future<void> _flush() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

final class FakeSource implements VoiceAudioSource {
  final controller = StreamController<VoiceAudioFrame>.broadcast(sync: true);
  var starts = 0;
  var stops = 0;

  @override
  Stream<VoiceAudioFrame> get frames => controller.stream;

  @override
  Future<void> start() async => starts++;

  @override
  Future<void> stop() async => stops++;

  void add(Uint8List pcm, int ms) {
    controller.add(VoiceAudioFrame(pcm, timestamp: Duration(milliseconds: ms)));
  }

  Future<void> close() => controller.close();
}

final class FakeSink implements VoiceAudioSink {
  final played = <Uint8List>[];
  var clears = 0;
  Completer<void>? gate;

  @override
  Future<void> play(Uint8List pcm16) async {
    final g = gate;
    if (g != null) await g.future;
    played.add(pcm16);
  }

  @override
  Future<void> clear() async => clears++;
}

final class FakeStreamingSink implements VoiceStreamingAudioSink {
  final enqueued = <Uint8List>[];
  var drains = 0;
  var clears = 0;
  Completer<void>? drainGate;

  @override
  Future<void> enqueue(Uint8List pcm16) async => enqueued.add(pcm16);

  @override
  Future<void> drain() async {
    drains++;
    final gate = drainGate;
    if (gate != null) await gate.future;
  }

  @override
  Future<void> play(Uint8List pcm16) async => enqueue(pcm16);

  @override
  Future<void> clear() async => clears++;
}

final class FakeStt implements VoiceSttClient {
  final calls = <Uint8List>[];
  final languages = <String?>[];
  Future<String> Function(Uint8List wav)? handler;

  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) {
    calls.add(wav);
    languages.add(language);
    return handler?.call(wav) ?? Future.value('hello');
  }
}

final class FakeTts implements VoiceTtsClient {
  final calls = <String>[];
  final voices = <String?>[];
  final controllers = <StreamController<Uint8List>>[];
  final cancels = <int>[];
  Object? failWith;

  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) {
    calls.add(text);
    voices.add(voice);
    final error = failWith;
    if (error != null) return Stream<Uint8List>.error(error);
    final c = StreamController<Uint8List>(onCancel: () => cancels.add(1));
    controllers.add(c);
    return c.stream;
  }
}

final class FakeWholeTts extends FakeTts implements VoiceStreamingTtsClient {
  @override
  bool get streamsWholeText => true;
}

final class FakeLiveTts
    implements VoiceTtsClient, VoiceStreamingTtsClient, VoiceLiveTextTtsClient {
  final turns = <FakeLiveTurn>[];

  @override
  bool get streamsWholeText => true;

  @override
  bool get streamsLiveText => true;

  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) =>
      throw UnimplementedError();

  @override
  VoiceTtsTurnStream startLiveTurn({String? voice}) {
    final turn = FakeLiveTurn();
    turns.add(turn);
    return turn;
  }
}

final class FakeLiveTurn implements VoiceTtsTurnStream {
  final texts = <String>[];
  final controller = StreamController<Uint8List>();
  var finished = false;
  var cancelled = false;

  @override
  Stream<Uint8List> get audio => controller.stream;

  @override
  void addText(String text) {
    texts.add(text);
    if (texts.length == 1) {
      controller.add(Uint8List.fromList([1, 2]));
    }
  }

  @override
  void finish() {
    finished = true;
    controller.add(Uint8List.fromList([3]));
    controller.close();
  }

  @override
  Future<void> cancel() async {
    cancelled = true;
    if (!controller.isClosed) await controller.close();
  }
}

final class FakeChat
    implements VoiceChatBridge, VoiceChatInterrupt, VoiceAudioChatBridge {
  final steered = <String>[];
  final audio = <(Uint8List, String, String)>[];
  final controller = StreamController<String>();
  final completes = StreamController<void>.broadcast(sync: true);
  var aborted = 0;

  @override
  Stream<String> get assistantTextDeltas => controller.stream;

  @override
  Stream<void> get assistantTurnCompletes => completes.stream;

  @override
  void steerUserText(String text) => steered.add(text);

  @override
  void interruptAssistant() => aborted++;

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
  late FakeSource source;
  late FakeSink sink;
  late FakeStt stt;
  late FakeTts tts;
  late FakeChat chat;

  VoiceLiveSession makeSession({
    VoiceLiveConfig config = const VoiceLiveConfig(),
  }) => VoiceLiveSession(
    source: source,
    sink: sink,
    stt: stt,
    tts: tts,
    chat: chat,
    config: config,
  );

  void feedUtterance(FakeSource src, {int endSpeechMs = 220}) {
    for (var t = 0; t <= endSpeechMs; t += 20) {
      src.add(speechFrame(), t);
    }
    for (var t = endSpeechMs + 20; t <= endSpeechMs + 720; t += 20) {
      src.add(silenceFrame(), t);
    }
  }

  setUp(() {
    source = FakeSource();
    sink = FakeSink();
    stt = FakeStt();
    tts = FakeTts();
    chat = FakeChat();
  });

  tearDown(() async {
    await source.close();
    await chat.controller.close();
    for (final c in tts.controllers) {
      if (!c.isClosed) await c.close();
    }
  });

  test(
    'starts idempotently, forwards turns, steers and speaks the answer',
    () async {
      final session = makeSession(
        config: const VoiceLiveConfig(language: 'ru', voice: 'alloy'),
      );
      final events = <VoiceLiveEvent>[];
      session.events.listen(events.add);
      await session.start();
      await session.start();
      expect(session.isRunning, isTrue);
      expect(source.starts, 1);
      feedUtterance(source);
      await _flush();
      expect(stt.calls, hasLength(1));
      expect(stt.languages.single, 'ru');
      expect(chat.steered, ['hello']);
      expect(events.whereType<VoiceLiveTranscriptEvent>().single.text, 'hello');

      chat.controller.add('Hi there. Next');
      await _flush();
      expect(tts.calls, ['Hi there.']);
      expect(tts.voices.single, 'alloy');
      final t = tts.controllers.single;
      t.add(Uint8List.fromList([1, 2]));
      await _flush();
      t.add(Uint8List.fromList([3]));
      await t.close();
      await _flush();
      expect(sink.played, [
        [1, 2],
        [3],
      ]);
      expect(
        events.whereType<VoiceLiveAssistantDeltaEvent>().map((e) => e.delta),
        ['Hi there. Next'],
      );
      expect(
        events.whereType<VoiceLiveStateEvent>().map((e) => e.state),
        containsAllInOrder([
          VoiceTurnState.listening,
          VoiceTurnState.thinking,
          VoiceTurnState.speaking,
          VoiceTurnState.listening,
        ]),
      );
      await session.stop();
      await session.stop();
      expect(session.isRunning, isFalse);
      expect(source.stops, 1);
      expect(sink.clears, greaterThanOrEqualTo(1));
      await session.dispose();
    },
  );

  test('empty and failing STT resume listening with a visible error', () async {
    final session = makeSession();
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    await session.start();
    stt.handler = (_) async => '   ';
    feedUtterance(source);
    await _flush();
    expect(chat.steered, isEmpty);
    expect(session.turn.state, VoiceTurnState.listening);

    stt.handler = (_) async => throw StateError('boom');
    feedUtterance(source, endSpeechMs: 300);
    await _flush();
    expect(
      events.whereType<VoiceLiveErrorEvent>().last.message,
      contains('STT failed'),
    );
    expect(session.turn.state, VoiceTurnState.listening);
    await session.stop();
  });

  test('TTS errors are events and a later sentence still works', () async {
    final session = makeSession();
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    await session.start();
    tts.failWith = StateError('no-audio');
    chat.controller.add('One.');
    await _flush();
    expect(
      events.whereType<VoiceLiveErrorEvent>().single.message,
      contains('TTS failed'),
    );
    tts.failWith = null;
    chat.controller.add('Two.');
    await _flush();
    expect(tts.calls, ['One.', 'Two.']);
    final t = tts.controllers.single;
    t.add(Uint8List.fromList([7]));
    await t.close();
    await _flush();
    expect(sink.played, [
      [7],
    ]);
    await session.stop();
  });

  test('barge-in cancels TTS, clears the sink and flushes chunker', () async {
    final session = makeSession();
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    await session.start();
    await _flush();
    chat.controller.add('Long answer. Tail');
    await _flush();
    expect(tts.calls, ['Long answer.']);
    final t = tts.controllers.single;
    t.add(Uint8List.fromList([1]));
    await _flush();
    expect(sink.played, [
      [1],
    ]);
    feedUtterance(source, endSpeechMs: 200);
    await _flush();
    expect(events.whereType<VoiceLiveBargeInEvent>(), isNotEmpty);
    expect(sink.clears, greaterThanOrEqualTo(1));
    expect(tts.cancels, isNotEmpty);
    expect(
      events.whereType<VoiceLiveStateEvent>().map((e) => e.state),
      contains(VoiceTurnState.speaking),
    );
    await session.stop();
  });

  test('assistant ignore tag stays silent and returns to listening', () async {
    final session = makeSession();
    final events = <VoiceLiveEvent>[];
    final sub = session.events.listen(events.add);
    await session.start();
    await _flush();
    chat.controller.add('[[IG');
    await _flush();
    expect(tts.calls, isEmpty);
    chat.controller.add('NORE]]');
    await _flush();
    chat.completes.add(null);
    await _flush();
    expect(tts.calls, isEmpty);
    expect(events.whereType<VoiceLiveErrorEvent>(), isEmpty);
    expect(session.turn.state, VoiceTurnState.listening);
    await session.stop();
    await sub.cancel();
  });

  test('stop cancels an in-flight TTS and empty deltas are ignored', () async {
    final session = makeSession();
    await session.start();
    await _flush();
    chat.controller.add('');
    chat.controller.add('');
    await _flush();
    expect(tts.calls, isEmpty);
    chat.controller.add('Speak me.');
    await _flush();
    expect(tts.calls, ['Speak me.']);
    sink.gate = Completer<void>();
    final t = tts.controllers.single;
    t.add(Uint8List.fromList([9]));
    await _flush();
    await session.stop();
    expect(source.stops, 1);
    sink.gate!.complete();
    await _flush();
  });

  test('host turn-based submitUtterance and interrupt paths', () async {
    final session = VoiceLiveSession(
      sink: sink,
      stt: stt,
      tts: tts,
      chat: chat,
    );
    await session.start();
    await session.submitUtterance(Uint8List(0));
    expect(stt.calls, isEmpty);
    await session.submitUtterance(
      Uint8List.fromList([1, 2, 3]),
      filename: 'memo.wav',
    );
    await _flush();
    expect(stt.calls, hasLength(1));
    expect(chat.steered, ['hello']);
    session.interrupt();
    await _flush();
    expect(sink.clears, greaterThanOrEqualTo(1));
    expect(chat.aborted, greaterThanOrEqualTo(1));
    expect(session.turn.state, VoiceTurnState.listening);
    // Stale deltas after an interrupt are ignored until the next steer.
    chat.controller.add('Stale answer.');
    await _flush();
    expect(tts.calls, isEmpty);
    await session.submitUtterance(
      Uint8List.fromList([4, 5, 6]),
      filename: 'next.wav',
    );
    await _flush();
    chat.controller.add('Fresh answer.');
    await _flush();
    expect(tts.calls, ['Fresh answer.']);
    final fresh = tts.controllers.single;
    fresh.add(Uint8List.fromList([8]));
    await _flush();
    expect(sink.played.any((p) => p.length == 1 && p[0] == 8), isTrue);
    await session.stop();
    await session.dispose();
  });
  test(
    'speaks every sentence and flushes the final fragment on completion',
    () async {
      final session = makeSession();
      await session.start();
      chat.controller.add('Привет! Я на связи');
      await _flush();
      expect(tts.calls, ['Привет!']);
      tts.controllers[0].add(Uint8List.fromList([1]));
      await tts.controllers[0].close();
      await _flush();
      expect(sink.played, [
        [1],
      ]);
      chat.completes.add(null);
      await _flush();
      expect(tts.calls, ['Привет!', 'Я на связи']);
      tts.controllers[1].add(Uint8List.fromList([2]));
      await tts.controllers[1].close();
      await _flush();
      expect(sink.played, [
        [1],
        [2],
      ]);
      await session.stop();
      await session.dispose();
    },
  );
  test('noise-only transcript is not sent to the agent', () async {
    final session = makeSession();
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    await session.start();
    stt.handler = (_) async => '<|speaker:0|> [noise]';
    await session.submitUtterance(Uint8List.fromList([1]));
    await _flush();
    expect(chat.steered, isEmpty);
    expect(session.turn.state, VoiceTurnState.listening);
    expect(events.whereType<VoiceLiveTranscriptEvent>().last.text, isEmpty);
    await session.stop();
    await session.dispose();
  });

  test('short first sentence merges with the next one', () async {
    final session = makeSession(
      config: const VoiceLiveConfig(minFirstChunkChars: 12),
    );
    await session.start();
    chat.controller.add('Привет! Как дела?');
    await _flush();
    expect(tts.calls, ['Привет! Как дела?']);
    final t = tts.controllers.single;
    t.add(Uint8List.fromList([1]));
    await t.close();
    await _flush();
    expect(sink.played, [
      [1],
    ]);
    await session.stop();
    await session.dispose();
  });

  test(
    'synthesizes queued sentences in parallel with ordered playback',
    () async {
      final session = makeSession();
      await session.start();
      chat.controller.add('One. Two.');
      await _flush();
      // Both sentences start synthesizing before the first one finishes
      // playing.
      expect(tts.calls, ['One.', 'Two.']);
      expect(tts.controllers, hasLength(2));
      tts.controllers[0].add(Uint8List.fromList([1]));
      tts.controllers[1].add(Uint8List.fromList([2]));
      await tts.controllers[0].close();
      await tts.controllers[1].close();
      await _flush();
      expect(sink.played, [
        [1],
        [2],
      ]);
      await session.stop();
      await session.dispose();
    },
  );
  test('submitAudioUtterance sends audio directly, bypassing STT', () async {
    final session = makeSession();
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    await session.start();
    await session.submitAudioUtterance(
      Uint8List.fromList([1, 2, 3]),
      filename: 'voice.m4a',
      mimeType: 'audio/mp4',
    );
    await _flush();
    expect(stt.calls, isEmpty);
    expect(chat.steered, isEmpty);
    expect(chat.audio, hasLength(1));
    expect(chat.audio.single.$1, [1, 2, 3]);
    expect(chat.audio.single.$2, 'voice.m4a');
    expect(chat.audio.single.$3, 'audio/mp4');
    expect(events.whereType<VoiceLiveTranscriptEvent>(), isEmpty);
    chat.controller.add('Слышу тебя.');
    await _flush();
    expect(tts.calls, ['Слышу тебя.']);
    await session.stop();
  });
  test(
    'end-call marker is stripped from deltas, TTS and emits an event',
    () async {
      final session = makeSession();
      final events = <VoiceLiveEvent>[];
      session.events.listen(events.add);
      await session.start();
      await session.submitAudioUtterance(
        Uint8List.fromList([1, 2, 3]),
        filename: 'voice.m4a',
        mimeType: 'audio/mp4',
      );
      await _flush();
      chat.controller.add('Хорошо, до связи. [[END_');
      chat.controller.add('VOICE_CALL]]');
      await _flush();
      expect(
        events.whereType<VoiceLiveAssistantDeltaEvent>().map((e) => e.delta),
        ['Хорошо, до связи. '],
      );
      expect(events.whereType<VoiceLiveEndCallEvent>(), hasLength(1));
      expect(tts.calls, ['Хорошо, до связи.']);
      await session.stop();
    },
  );
  test('empty assistant turn returns to listening with an error', () async {
    final session = makeSession();
    final events = <VoiceLiveEvent>[];
    session.events.listen(events.add);
    await session.start();
    await session.submitAudioUtterance(
      Uint8List.fromList([1, 2, 3]),
      filename: 'voice.m4a',
      mimeType: 'audio/mp4',
    );
    await _flush();
    chat.completes.add(null);
    await _flush();
    expect(events.whereType<VoiceLiveErrorEvent>(), isNotEmpty);
    expect(session.turn.state, VoiceTurnState.listening);
    await session.stop();
  });

  test(
    'streaming TTS client receives whole reply text in one request',
    () async {
      final wholeTts = FakeWholeTts();
      final session = VoiceLiveSession(
        source: source,
        sink: sink,
        stt: stt,
        tts: wholeTts,
        chat: chat,
      );
      await session.start();
      chat.controller.add('Привет. ');
      chat.controller.add('Как дела?');
      await _flush();
      chat.completes.add(null);
      await _flush();
      expect(wholeTts.calls, ['Привет. Как дела?']);
      expect(wholeTts.controllers, hasLength(1));
      wholeTts.controllers.single.add(Uint8List.fromList([1, 2, 3, 4]));
      await wholeTts.controllers.single.close();
      await _flush();
      expect(sink.played, hasLength(1));
      await session.stop();
      await source.close();
    },
  );

  test('assistant /break cuts current playback and speaks the rest', () async {
    final wholeTts = FakeWholeTts();
    final session = VoiceLiveSession(
      source: source,
      sink: sink,
      stt: stt,
      tts: wholeTts,
      chat: chat,
    );
    final deltas = <String>[];
    session.events.listen((event) {
      if (event is VoiceLiveAssistantDeltaEvent) deltas.add(event.delta);
    });
    await session.start();
    chat.controller.add('Старый ответ');
    await _flush();
    chat.completes.add(null);
    await _flush();
    expect(wholeTts.calls, ['Старый ответ']);
    final old = wholeTts.controllers.single;
    sink.gate = Completer<void>();
    old.add(Uint8List.fromList([1, 2, 3, 4]));
    await _flush();
    expect(session.playbackStatus(), contains('speaking=true'));
    expect(session.playbackStatus(), contains('Старый ответ'));
    chat.controller.add('/break ');
    chat.controller.add('Новый ответ');
    await _flush();
    chat.completes.add(null);
    await _flush();
    expect(sink.clears, greaterThan(0));
    expect(wholeTts.calls, ['Старый ответ', 'Новый ответ']);
    expect(deltas.join(), 'Старый ответНовый ответ');
    final fresh = wholeTts.controllers.last;
    sink.gate = null;
    fresh.add(Uint8List.fromList([9, 9, 9, 9]));
    await fresh.close();
    await _flush();
    expect(sink.played.any((b) => b.length == 4 && b.first == 9), isTrue);
    await session.stop();
  });

  test('streaming sink enqueues every chunk then drains once', () async {
    final streaming = FakeStreamingSink();
    final session = VoiceLiveSession(
      source: source,
      sink: streaming,
      stt: stt,
      tts: tts,
      chat: chat,
    );
    await session.start();
    feedUtterance(source);
    await _flush();
    chat.controller.add('Hi there.');
    await _flush();
    final ttsController = tts.controllers.single;
    ttsController.add(Uint8List.fromList([1, 2]));
    await _flush();
    ttsController.add(Uint8List.fromList([3, 4]));
    await ttsController.close();
    await _flush();
    expect(streaming.enqueued, [
      [1, 2],
      [3, 4],
    ]);
    expect(streaming.drains, 1);
    await session.stop();
  });
  test(
    'transcript decorator decorates model input, not the UI transcript',
    () async {
      final session = makeSession(
        config: VoiceLiveConfig(
          transcriptDecorator: (text) => '[voice interruption] $text',
        ),
      );
      final events = <VoiceLiveEvent>[];
      final sub = session.events.listen(events.add);
      await session.start();
      await session.submitTranscript('продолжай');
      await _flush();
      expect(chat.steered, ['[voice interruption] продолжай']);
      final transcripts = events
          .whereType<VoiceLiveTranscriptEvent>()
          .map((e) => e.text)
          .toList();
      expect(transcripts.last, 'продолжай');
      await session.dispose();
      await sub.cancel();
    },
  );
  test(
    'live text TTS receives deltas while the assistant is still streaming',
    () async {
      final liveTts = FakeLiveTts();
      final session = VoiceLiveSession(
        source: source,
        sink: sink,
        stt: stt,
        tts: liveTts,
        chat: chat,
        config: const VoiceLiveConfig(),
      );
      await session.start();
      feedUtterance(source);
      await _flush();
      expect(chat.steered, ['hello']);

      chat.controller.add('Привет, ');
      await _flush();
      expect(liveTts.turns, hasLength(1));
      final live = liveTts.turns.single;
      expect(live.texts, ['Привет, ']);
      // The first audio chunk reaches the speaker BEFORE text.done.
      expect(sink.played, [
        [1, 2],
      ]);
      expect(live.finished, isFalse);

      chat.controller.add('как дела?');
      await _flush();
      expect(live.texts, ['Привет, ', 'как дела?']);
      chat.completes.add(());
      await _flush();
      expect(live.finished, isTrue);
      expect(sink.played, [
        [1, 2],
        [3],
      ]);
      await session.dispose();
    },
  );
  test(
    'live text TTS speaks the next assistant segment after a tool-call boundary',
    () async {
      final liveTts = FakeLiveTts();
      final session = VoiceLiveSession(
        source: source,
        sink: sink,
        stt: stt,
        tts: liveTts,
        chat: chat,
        config: const VoiceLiveConfig(),
      );
      await session.start();
      feedUtterance(source);
      await _flush();
      expect(chat.steered, ['hello']);

      // Linking phrase before the tool call.
      chat.controller.add('Сейчас гляну.');
      await _flush();
      expect(liveTts.turns, hasLength(1));
      expect(liveTts.turns.first.finished, isFalse);
      // MessageEndEvent before the tool call closes the segment.
      chat.completes.add(());
      await _flush();
      expect(liveTts.turns.first.finished, isTrue);

      // The final answer after the tool call must open a NEW live turn.
      chat.controller.add('Проверил: открытых пулреквестов шесть.');
      await _flush();
      expect(liveTts.turns, hasLength(2));
      expect(
        liveTts.turns.last.texts.join(),
        'Проверил: открытых пулреквестов шесть.',
      );
      expect(
        sink.played.where((b) => b.length == 2 && b.first == 1),
        isNotEmpty,
      );
      chat.completes.add(());
      await _flush();
      expect(liveTts.turns.last.finished, isTrue);
      await session.dispose();
    },
  );
}
