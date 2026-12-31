import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

import 'test_audio.dart';

final class _FakeScorer implements TurnEndScorer {
  _FakeScorer({this.value = 0.9});

  double value;
  int inits = 0;
  int calls = 0;

  @override
  Future<void> init() async => inits++;

  @override
  void reset() {}

  @override
  Future<double> probability(Uint8List pcm16) async {
    calls++;
    return value;
  }
}

/// Feeds 20 ms frames at [fromMs]..[toMs] and lets the async scorer land
/// between frames, the way a real audio stream would.
Future<void> _feed(
  VoiceTurnController c, {
  required bool speech,
  required int fromMs,
  required int toMs,
}) async {
  for (var t = fromMs; t <= toMs; t += 20) {
    c.feedAudio(
      speech ? speechFrame() : silenceFrame(),
      timestamp: Duration(milliseconds: t),
    );
    await Future<void>.delayed(Duration.zero);
  }
}

List<VoiceTurnPhase> _phases(List<VoiceTurnEvent> events) =>
    events.whereType<VoicePhaseChangedEvent>().map((e) => e.phase).toList();

void main() {
  group('voice_turn_controller smart-turn phases (AC1)', () {
    test(
      'complete score commits at the base pause and runs the phase machine',
      () async {
        final scorer = _FakeScorer(value: 0.9);
        final c = VoiceTurnController(
          endOfTurn: EndOfTurnDetector(scorer: scorer),
        );
        final events = <VoiceTurnEvent>[];
        c.events.listen(events.add);
        expect(c.phase, VoiceTurnPhase.listening);
        expect(c.smartTurnActive, isTrue);
        c.startListening();
        c.updatePartialTranscript('посмотри в файле и');
        await _feed(c, speech: true, fromMs: 0, toMs: 400);
        // Speech ended at 400 ms; the heuristic would wait until 1800 ms.
        await _feed(c, speech: false, fromMs: 420, toMs: 1040);
        expect(events.whereType<VoiceUtteranceReadyEvent>(), hasLength(1));
        expect(_phases(events), [VoiceTurnPhase.softEnded]);
        expect(scorer.calls, 1);
        // The reopen window (800 ms after the commit) expires → answering.
        await _feed(c, speech: false, fromMs: 1060, toMs: 1900);
        expect(_phases(events), [
          VoiceTurnPhase.softEnded,
          VoiceTurnPhase.answering,
        ]);
        c.startListening();
        expect(_phases(events), [
          VoiceTurnPhase.softEnded,
          VoiceTurnPhase.answering,
          VoiceTurnPhase.closed,
          VoiceTurnPhase.listening,
        ]);
        expect(c.phase, VoiceTurnPhase.listening);
        expect(c.outputGated, isFalse);
      },
    );

    test('incomplete score delays the commit by incompleteDelay and gates '
        'output', () async {
      final scorer = _FakeScorer(value: 0.1);
      final c = VoiceTurnController(
        endOfTurn: EndOfTurnDetector(scorer: scorer),
      );
      final events = <VoiceTurnEvent>[];
      c.events.listen(events.add);
      c.startListening();
      await _feed(c, speech: true, fromMs: 0, toMs: 400);
      await _feed(c, speech: false, fromMs: 420, toMs: 1500);
      expect(
        events.whereType<VoiceUtteranceReadyEvent>(),
        isEmpty,
        reason: '600 ms base pause + 600 ms incompleteDelay = 1600 ms',
      );
      await _feed(c, speech: false, fromMs: 1520, toMs: 1600);
      expect(events.whereType<VoiceUtteranceReadyEvent>(), hasLength(1));
      expect(c.phase, VoiceTurnPhase.softEnded);
      expect(c.outputGated, isTrue, reason: 'output gated up to maxWait');
      // Gating never outlives maxWait (2 s from the last speech frame).
      await _feed(c, speech: false, fromMs: 1620, toMs: 2420);
      expect(c.outputGated, isFalse);
      expect(c.phase, VoiceTurnPhase.answering);
    });

    test(
      'resumed speech inside the reopen window reopens the same turn',
      () async {
        final scorer = _FakeScorer(value: 0.9);
        final c = VoiceTurnController(
          endOfTurn: EndOfTurnDetector(scorer: scorer),
        );
        final events = <VoiceTurnEvent>[];
        c.events.listen(events.add);
        c.startListening();
        await _feed(c, speech: true, fromMs: 0, toMs: 400);
        await _feed(c, speech: false, fromMs: 420, toMs: 1040);
        expect(events.whereType<VoiceUtteranceReadyEvent>(), hasLength(1));
        expect(_phases(events), [VoiceTurnPhase.softEnded]);
        // Resume speaking inside the 800 ms reopen window.
        await _feed(c, speech: true, fromMs: 1060, toMs: 1400);
        expect(events.whereType<VoiceTurnReopenedEvent>(), hasLength(1));
        expect(events.whereType<VoiceBargeInEvent>(), isEmpty);
        expect(events.whereType<VoiceClearAudioBufferEvent>(), isEmpty);
        expect(c.phase, VoiceTurnPhase.listening);
        // The reopened turn commits again with the WHOLE utterance audio.
        await _feed(c, speech: false, fromMs: 1420, toMs: 2200);
        final utterances = events
            .whereType<VoiceUtteranceReadyEvent>()
            .toList();
        expect(utterances, hasLength(2));
        expect(
          utterances.last.wavBytes.length,
          greaterThan(utterances.first.wavBytes.length),
          reason: 'the reopened turn keeps its earlier audio',
        );
        expect(_phases(events), [
          VoiceTurnPhase.softEnded,
          VoiceTurnPhase.listening,
          VoiceTurnPhase.softEnded,
        ]);
      },
    );

    test('speech after the reopen window is a normal barge-in', () async {
      final scorer = _FakeScorer(value: 0.9);
      final c = VoiceTurnController(
        endOfTurn: EndOfTurnDetector(scorer: scorer),
      );
      final events = <VoiceTurnEvent>[];
      c.events.listen(events.add);
      var cancelled = 0;
      c.addCancelListener(() => cancelled++);
      c.startListening();
      await _feed(c, speech: true, fromMs: 0, toMs: 400);
      await _feed(c, speech: false, fromMs: 420, toMs: 1900);
      expect(c.phase, VoiceTurnPhase.answering);
      expect(events.whereType<VoiceUtteranceReadyEvent>(), hasLength(1));
      await _feed(c, speech: true, fromMs: 1920, toMs: 2200);
      expect(events.whereType<VoiceTurnReopenedEvent>(), isEmpty);
      expect(events.whereType<VoiceBargeInEvent>(), hasLength(1));
      expect(cancelled, 1);
      expect(c.phase, VoiceTurnPhase.listening);
    });

    test(
      'REG: without a scorer the controller keeps the heuristic timeline',
      () async {
        final c = VoiceTurnController();
        final events = <VoiceTurnEvent>[];
        c.events.listen(events.add);
        expect(c.smartTurnActive, isFalse);
        expect(c.outputGated, isFalse);
        c.startListening();
        c.updatePartialTranscript('посмотри в файле и');
        await _feed(c, speech: true, fromMs: 0, toMs: 400);
        await _feed(c, speech: false, fromMs: 420, toMs: 1780);
        expect(
          events.whereType<VoiceUtteranceReadyEvent>(),
          isEmpty,
          reason: 'extended silence is 1400 ms after speech end at 400 ms',
        );
        await _feed(c, speech: false, fromMs: 1800, toMs: 1800);
        expect(events.whereType<VoiceUtteranceReadyEvent>(), hasLength(1));
        expect(_phases(events), [VoiceTurnPhase.answering]);
        expect(events.whereType<VoiceTurnReopenedEvent>(), isEmpty);
        // Speech while thinking is still a barge-in — no reopen window.
        await _feed(c, speech: true, fromMs: 1820, toMs: 2100);
        expect(events.whereType<VoiceBargeInEvent>(), hasLength(1));
      },
    );
  

    test('warmUpScorer loads the model through the controller', () async {
      final scorer = _FakeScorer();
      final c = VoiceTurnController(
        endOfTurn: EndOfTurnDetector(scorer: scorer),
      );
      expect(await c.warmUpScorer(), isTrue);
      expect(scorer.inits, 1);
      // A scorer that cannot load its asset never fails the call (E1).
      final broken = VoiceTurnController(
        endOfTurn: EndOfTurnDetector(scorer: _BrokenScorer()),
      );
      expect(await broken.warmUpScorer(), isFalse);
      expect(broken.smartTurnActive, isFalse);
    });
  });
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
