import 'dart:async';
import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

Future<void> _flush() async {
  for (var i = 0; i < 25; i++) {
    await Future<void>.delayed(Duration.zero);
  }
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

  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) {
    calls.add(text);
    final controller = StreamController<Uint8List>();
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

void main() {
  late _Sink sink;
  late _Tts tts;
  late _Chat chat;
  late VoiceLiveSession session;
  late List<VoiceLiveEvent> events;

  setUp(() async {
    sink = _Sink();
    tts = _Tts();
    chat = _Chat();
    events = [];
    session = VoiceLiveSession(sink: sink, stt: _Stt(), tts: tts, chat: chat);
  });

  tearDown(() async {
    await session.stop();
    await session.dispose();
    await chat.deltas.close();
    await chat.completes.close();
  });

  test('barge-in truncates the reply to the played audio (C5)', () async {
    sink.playDelayMs = 250;
    session.events.listen(events.add);
    await session.start();
    chat.deltas.add('One two. Three four. Five');
    await _flush();
    expect(tts.calls, ['One two.', 'Three four.']);
    // Two sentences play back to back: ~500 ms of audio reached the speaker.
    tts.controllers[0].add(Uint8List.fromList(List<int>.filled(320, 1)));
    await tts.controllers[0].close();
    tts.controllers[1].add(Uint8List.fromList(List<int>.filled(320, 2)));
    await Future<void>.delayed(const Duration(milliseconds: 620));
    await _flush();

    session.interrupt();
    await _flush();

    final truncation = events.whereType<VoiceLivePlayedTruncateEvent>().single
        .truncation;
    expect(session.lastPlayedTruncation, truncation);
    expect(truncation.sent, 'One two. Three four. Five');
    expect(truncation.playedMs, greaterThanOrEqualTo(400));
    expect(truncation.truncated, isTrue);
    expect(truncation.heard, isNot(equals(truncation.sent)));
    expect(
      truncation.sent.startsWith(truncation.heard),
      isTrue,
      reason: 'the heard part is a prefix of what the model wrote',
    );
    expect(
      truncation.sent
          .substring(truncation.heard.length)
          .trim()
          .replaceFirst(RegExp(r'^[.,!?…;:—-]+\s*'), ''),
      truncation.unheard,
    );
    // The model history must never keep text for unplayed audio.
    expect(truncation.unheard, contains('Five'));
  });

  test('a fully played reply is never truncated', () async {
    session.events.listen(events.add);
    await session.start();
    chat.deltas.add('One two. Three four. Five');
    await _flush();
    tts.controllers[0].add(Uint8List.fromList(List<int>.filled(320, 1)));
    await tts.controllers[0].close();
    await _flush();
    tts.controllers[1].add(Uint8List.fromList(List<int>.filled(320, 2)));
    await tts.controllers[1].close();
    await _flush();
    chat.completes.add(null);
    await _flush();
    expect(tts.calls, ['One two.', 'Three four.', 'Five']);
    tts.controllers[2].add(Uint8List.fromList(List<int>.filled(320, 3)));
    await tts.controllers[2].close();
    await _flush();
    // The flush plays the final fragment, so the whole reply reached the user.
    expect(sink.played, hasLength(3));

    session.interrupt();
    await _flush();
    final truncation = events.whereType<VoiceLivePlayedTruncateEvent>().single
        .truncation;
    expect(truncation.fullyPlayed, isTrue);
    expect(truncation.unheard, isEmpty);
    expect(truncation.heard, truncation.sent);
  });

  test('nothing played means the whole reply stays unheard', () async {
    sink.playDelayMs = 0;
    session.events.listen(events.add);
    await session.start();
    chat.deltas.add('One two. Three four. Five');
    await _flush();
    session.interrupt();
    await _flush();
    final truncation = events.whereType<VoiceLivePlayedTruncateEvent>().single
        .truncation;
    expect(truncation.heard, isEmpty);
    expect(truncation.unheard, 'One two. Three four. Five');
  });
}
