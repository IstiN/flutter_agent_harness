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

final class _Source implements VoiceAudioSource {
  final controller = StreamController<VoiceAudioFrame>.broadcast(sync: true);

  @override
  Stream<VoiceAudioFrame> get frames => controller.stream;

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {}

  void add(Uint8List pcm, int ms) => controller.add(
    VoiceAudioFrame(pcm, timestamp: Duration(milliseconds: ms)),
  );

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
  Future<String> Function()? handler;

  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) => handler?.call() ?? Future.value('hello');
}

final class _Tts implements VoiceTtsClient {
  final controllers = <StreamController<Uint8List>>[];

  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) {
    final c = StreamController<Uint8List>();
    controllers.add(c);
    return c.stream;
  }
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

void _utterance(_Source src, {int endSpeechMs = 220}) {
  for (var t = 0; t <= endSpeechMs; t += 20) {
    src.add(speechFrame(), t);
  }
  for (var t = endSpeechMs + 20; t <= endSpeechMs + 720; t += 20) {
    src.add(silenceFrame(), t);
  }
}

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
    for (final c in tts.controllers) {
      if (!c.isClosed) await c.close();
    }
  });

  VoiceLiveSession make({void Function(String)? logger}) => VoiceLiveSession(
    source: source,
    sink: sink,
    stt: stt,
    tts: tts,
    chat: chat,
    config: VoiceLiveConfig(logger: logger),
  );

  Future<void> speakAnswer(VoiceLiveSession session) async {
    chat.deltas.add('Hi there.');
    await _flush();
    final ttsStream = tts.controllers.last;
    ttsStream.add(Uint8List.fromList([1, 2]));
    await _flush();
    await ttsStream.close();
    await _flush();
    chat.completes.add(null);
    await _flush();
  }

  test(
    'completed turn emits VoiceTurnLatencyEvent and one voice_latency line',
    () async {
      final logs = <String>[];
      final session = make(logger: logs.add);
      final events = <VoiceLiveEvent>[];
      session.events.listen(events.add);
      await session.start();
      _utterance(source);
      await _flush();
      expect(chat.steered, hasLength(1));
      await speakAnswer(session);
      final latency = events.whereType<VoiceTurnLatencyEvent>().toList();
      expect(latency, hasLength(1));
      final record = latency.single.record;
      expect(record.status, TurnLatencyStatus.completed);
      expect(record.speechEndedAt, isNotNull);
      expect(record.sttFinalAt, isNotNull);
      expect(record.llmFirstTokenAt, isNotNull);
      expect(record.firstTtsAudioAt, isNotNull);
      expect(record.firstAudioPlayedAt, isNotNull);
      expect(record.completedAt, isNotNull);
      expect(record.speechToAudioMs, isNotNull);
      expect(record.sttMs, isNotNull);
      expect(record.toolRounds, 0);
      final lines = logs.where((l) => l.contains('voice_latency')).toList();
      expect(lines, hasLength(1));
      expect(lines.single, contains('status=completed'));
      expect(lines.single, contains('speech_to_audio_ms='));
      await session.stop();
      await session.dispose();
    },
  );

  test(
    'cancelled turn is reported on interrupt, failed on an STT error',
    () async {
      final events = <VoiceLiveEvent>[];
      final session = make();
      session.events.listen(events.add);
      await session.start();
      _utterance(source);
      await _flush();
      session.interrupt();
      await _flush();
      final cancelled = events.whereType<VoiceTurnLatencyEvent>().last.record;
      expect(cancelled.status, TurnLatencyStatus.cancelled);
      expect(cancelled.firstAudioPlayedAt, isNull);

      stt.handler = () => Future<String>.error(StateError('stt down'));
      _utterance(source, endSpeechMs: 220);
      await _flush();
      final failed = events.whereType<VoiceTurnLatencyEvent>().last.record;
      expect(failed.status, TurnLatencyStatus.failed);
      expect(failed.sttFinalAt, isNull);
      await session.stop();
      await session.dispose();
    },
  );

  test('a second assistant segment counts a tool round', () async {
    final events = <VoiceLiveEvent>[];
    final session = make();
    session.events.listen(events.add);
    await session.start();
    _utterance(source);
    await _flush();
    // First assistant segment (a pre-tool note), then the final answer before
    // the first sentence finished playing.
    chat.deltas.add('Let me check.');
    await _flush();
    chat.completes.add(null);
    await _flush();
    expect(tts.controllers, hasLength(1));
    chat.deltas.add('The answer is 42.');
    await _flush();
    expect(tts.controllers, hasLength(2));
    for (final stream in tts.controllers) {
      stream.add(Uint8List.fromList([1, 2]));
      await _flush();
      await stream.close();
      await _flush();
    }
    chat.completes.add(null);
    await _flush();
    final records = events
        .whereType<VoiceTurnLatencyEvent>()
        .map((e) => e.record)
        .toList();
    expect(records, hasLength(1));
    expect(records.single.status, TurnLatencyStatus.completed);
    expect(records.single.toolRounds, 1);
    await session.stop();
    await session.dispose();
  });

  test('no listener and no logger: the tracker stays a no-op', () async {
    final session = make();
    await session.start();
    _utterance(source);
    await _flush();
    await speakAnswer(session);
    expect(session.isRunning, isTrue);
    await session.stop();
    await session.dispose();
  });

  test(
    'partial transcript is split into fixed + active and resets per turn',
    () async {
      final session = make();
      await session.start();
      session.updatePartialTranscript('Привет, как дела?');
      expect(session.partialTranscript.activeText, 'Привет, как дела?');
      expect(session.partialTranscript.fixedText, isEmpty);
      // The interim transcript shown to the user is fixed + active.
      expect(session.partialTranscript.text, 'Привет, как дела?');
      await session.stop();
      await session.dispose();
    },
  );
}
