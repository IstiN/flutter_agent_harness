import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

import 'test_audio.dart';

final class _FakeScorer implements TurnEndScorer {
  _FakeScorer({this.value = 0.9});

  double value;
  int inits = 0;
  int resets = 0;
  final List<Uint8List> scored = <Uint8List>[];
  Object? initError;
  Object? probabilityError;

  @override
  Future<void> init() async {
    inits++;
    final error = initError;
    if (error != null) throw error;
  }

  @override
  void reset() => resets++;

  @override
  Future<double> probability(Uint8List pcm16) async {
    scored.add(pcm16);
    final error = probabilityError;
    if (error != null) throw error;
    return value;
  }
}

void _speech(EndOfTurnDetector d, {required int fromMs, required int toMs}) {
  for (var t = fromMs; t <= toMs; t += 20) {
    d.noteAudio(speechFrame());
    d.noteSpeech(Duration(milliseconds: t));
  }
}

void main() {
  group('smart_turn detector', () {
    test(
      'complete score commits at the base pause, not the 1400 ms heuristic',
      () async {
        final scorer = _FakeScorer(value: 0.92);
        final d = EndOfTurnDetector(
          scorer: scorer,
          smart: const SmartTurnConfig(logger: null),
        );
        d.updatePartialTranscript('посмотри в файле и');
        _speech(d, fromMs: 0, toMs: 400);
        // Heuristic would need the extended silence (1400 ms) here.
        expect(d.effectiveSilence, const Duration(milliseconds: 1400));
        expect(d.scoreDue(const Duration(milliseconds: 900)), isFalse);
        expect(d.scoreDue(const Duration(milliseconds: 1000)), isTrue);
        final probability = await d.scoreTurn(
          const Duration(milliseconds: 1000),
        );
        expect(probability, closeTo(0.92, 1e-9));
        expect(d.turnEndProbability, closeTo(0.92, 1e-9));
        expect(scorer.inits, 1, reason: 'lazy init on the first pass');
        expect(
          scorer.scored.single.length,
          greaterThan(wavHeaderBytes),
          reason: 'scorer receives the turn audio',
        );
        expect(d.smartTurnActive, isTrue);
        expect(
          d.decide(const Duration(milliseconds: 1000)),
          TurnEndDecision.complete,
        );
        expect(
          d.decide(const Duration(milliseconds: 1020)),
          TurnEndDecision.complete,
        );
        // Before the base pause nothing is decided, score or not.
        expect(
          d.decide(const Duration(milliseconds: 900)),
          TurnEndDecision.none,
        );
        // A confirmed turn is not re-scored.
        expect(d.scoreDue(const Duration(milliseconds: 1400)), isFalse);
      },
    );

    test(
      'incomplete score waits incompleteDelay and gates output to maxWait',
      () async {
        final scorer = _FakeScorer(value: 0.1);
        final d = EndOfTurnDetector(scorer: scorer);
        _speech(d, fromMs: 0, toMs: 400);
        expect(d.scoreDue(const Duration(milliseconds: 1000)), isTrue);
        await d.scoreTurn(const Duration(milliseconds: 1000));
        // 600 (base pause) + 600 (incompleteDelay) = 1200 ms after speech end,
        // and speech ended at 400 ms → commit at 1600 ms.
        expect(
          d.decide(const Duration(milliseconds: 1000)),
          TurnEndDecision.none,
        );
        expect(
          d.decide(const Duration(milliseconds: 1580)),
          TurnEndDecision.none,
        );
        expect(
          d.decide(const Duration(milliseconds: 1620)),
          TurnEndDecision.incomplete,
        );
        expect(d.isOutputGated(const Duration(milliseconds: 1620)), isTrue);
        // The unconfirmed turn is re-scored every incompleteDelay.
        expect(d.scoreDue(const Duration(milliseconds: 1580)), isFalse);
        expect(d.scoreDue(const Duration(milliseconds: 1620)), isTrue);
        // A later confirmation releases the gate.
        scorer.value = 0.9;
        await d.scoreTurn(const Duration(milliseconds: 1620));
        expect(d.isOutputGated(const Duration(milliseconds: 1620)), isFalse);
        expect(
          d.decide(const Duration(milliseconds: 1620)),
          TurnEndDecision.complete,
        );
      },
    );

    test('maxWait caps both the wait and the output gate', () async {
      final scorer = _FakeScorer(value: 0.2);
      final d = EndOfTurnDetector(scorer: scorer);
      _speech(d, fromMs: 0, toMs: 400);
      // The scorer never answers: the turn still commits at maxWait.
      expect(d.scoreDue(const Duration(milliseconds: 1000)), isTrue);
      // speech ended at 400 ms → maxWait (2000 ms) elapses at 2400 ms.
      expect(
        d.decide(const Duration(milliseconds: 2380)),
        TurnEndDecision.none,
      );
      expect(
        d.decide(const Duration(milliseconds: 2400)),
        TurnEndDecision.incomplete,
      );
      expect(d.isOutputGated(const Duration(milliseconds: 2400)), isFalse);
      expect(d.scoreDue(const Duration(milliseconds: 2500)), isFalse);
    });

    test('new speech invalidates the stale score', () async {
      final scorer = _FakeScorer(value: 0.95);
      final d = EndOfTurnDetector(scorer: scorer);
      _speech(d, fromMs: 0, toMs: 400);
      await d.scoreTurn(const Duration(milliseconds: 1000));
      expect(d.turnEndProbability, isNotNull);
      d.noteSpeech(const Duration(milliseconds: 1200));
      expect(d.turnEndProbability, isNull);
      expect(d.scoreDue(const Duration(milliseconds: 1400)), isFalse);
      expect(d.scoreDue(const Duration(milliseconds: 1800)), isTrue);
    });

    test('audio window keeps only the tail of the turn', () async {
      final scorer = _FakeScorer();
      final d = EndOfTurnDetector(scorer: scorer);
      d.noteSpeech(Duration.zero);
      final chunk = Uint8List(1000);
      final passes = smartTurnAudioWindowBytes ~/ chunk.length + 10;
      for (var i = 0; i < passes; i++) {
        d.noteAudio(chunk);
      }
      await d.scoreTurn(const Duration(milliseconds: 700));
      expect(scorer.scored.single.length, smartTurnAudioWindowBytes);
      d.noteAudio(Uint8List(0));
      d.reset();
      expect(scorer.resets, 1);
      await d.scoreTurn(const Duration(milliseconds: 700));
      expect(
        scorer.scored,
        hasLength(1),
        reason: 'nothing to score after reset',
      );
    });

    test(
      'probability is clamped to 0..1 and NaN is treated as incomplete',
      () async {
        final scorer = _FakeScorer(value: 1.7);
        final d = EndOfTurnDetector(scorer: scorer);
        _speech(d, fromMs: 0, toMs: 400);
        expect(await d.scoreTurn(const Duration(milliseconds: 1000)), 1.0);
        scorer.value = double.nan;
        d.noteSpeech(const Duration(milliseconds: 1220));
        expect(await d.scoreTurn(const Duration(milliseconds: 2000)), 0.0);
        expect(d.turnEndProbability, 0.0);
      },
    );
  });

  group('smart_turn fallback (E1)', () {
    test(
      'a throwing scorer falls back to the heuristic and logs once',
      () async {
        final logs = <String>[];
        final scorer = _FakeScorer()..probabilityError = StateError('no model');
        final d = EndOfTurnDetector(
          scorer: scorer,
          smart: SmartTurnConfig(logger: logs.add),
        );
        d.updatePartialTranscript('посмотри в файле и');
        _speech(d, fromMs: 0, toMs: 400);
        expect(await d.scoreTurn(const Duration(milliseconds: 1000)), isNull);
        expect(d.smartTurnActive, isFalse);
        // The heuristic timeline is now authoritative: extended silence.
        expect(
          d.decide(const Duration(milliseconds: 1200)),
          TurnEndDecision.none,
        );
        expect(
          d.decide(const Duration(milliseconds: 1820)),
          TurnEndDecision.complete,
        );
        // A second failing pass does not spam the log.
        await d.scoreTurn(const Duration(milliseconds: 2000));
        expect(logs, hasLength(1));
        expect(logs.single, contains('smart-turn scorer unavailable'));
        expect(d.scoreDue(const Duration(milliseconds: 2500)), isFalse);
      },
    );

    test(
      'a failing init falls back to the heuristic without throwing',
      () async {
        final logs = <String>[];
        final scorer = _FakeScorer()..initError = StateError('asset missing');
        final d = EndOfTurnDetector(
          scorer: scorer,
          smart: SmartTurnConfig(logger: logs.add),
        );
        expect(await d.warmUpScorer(), isFalse);
        expect(d.smartTurnActive, isFalse);
        expect(logs, hasLength(1));
        d.noteSpeech(Duration.zero);
        await d.scoreTurn(const Duration(milliseconds: 1000));
        expect(scorer.scored, isEmpty);
        expect(
          d.decide(const Duration(milliseconds: 700)),
          TurnEndDecision.complete,
        );
      },
    );

    test('warmUpScorer initialises the model once and is reusable', () async {
      final scorer = _FakeScorer();
      final d = EndOfTurnDetector(scorer: scorer);
      expect(await d.warmUpScorer(), isTrue);
      expect(await d.warmUpScorer(), isTrue);
      await d.scoreTurn(const Duration(milliseconds: 700));
      expect(scorer.inits, 2);
    });
  });

  group('smart_turn REG: no scorer keeps the heuristic timeline', () {
    List<TurnEndDecision> timeline(EndOfTurnDetector d) => [
      for (var t = 0; t <= 1800; t += 20) d.decide(Duration(milliseconds: t)),
    ];

    test('scorer absent == scorer disabled == plain heuristic', () {
      EndOfTurnDetector build(bool? smartEnabled) {
        final d = smartEnabled == null
            ? EndOfTurnDetector()
            : EndOfTurnDetector(
                scorer: _FakeScorer(value: 1),
                smart: SmartTurnConfig(smartTurnEnabled: smartEnabled),
              );
        d.updatePartialTranscript('посмотри в файле и');
        for (var t = 0; t <= 220; t += 20) {
          d.noteAudio(speechFrame());
          d.noteSpeech(Duration(milliseconds: t));
        }
        return d;
      }

      final plain = build(null);
      final disabled = build(false);
      expect(plain.smartTurnActive, isFalse);
      expect(disabled.smartTurnActive, isFalse);
      expect(timeline(plain), timeline(disabled));
      // 1400 ms extended silence after speech ended at 220 ms — exactly as
      // before this change (not a single millisecond earlier).
      expect(timeline(plain).indexOf(TurnEndDecision.complete) * 20, 1620);
      expect(plain.effectiveSilence, const Duration(milliseconds: 1400));
      expect(plain.scoreDue(const Duration(seconds: 5)), isFalse);
      expect(plain.isOutputGated(const Duration(seconds: 5)), isFalse);
    });

    test('heuristic base silence is unchanged for a finished phrase', () {
      final d = EndOfTurnDetector()..noteSpeech(Duration.zero);
      d.updatePartialTranscript('готово.');
      expect(d.decide(const Duration(milliseconds: 580)), TurnEndDecision.none);
      expect(
        d.decide(const Duration(milliseconds: 600)),
        TurnEndDecision.complete,
      );
      expect(d.shouldEndTurn(const Duration(milliseconds: 600)), isTrue);
    });
  });

  group('smart_turn config defaults', () {
    test('card defaults: 0.5 threshold, 800/600/2000 ms', () {
      const config = SmartTurnConfig();
      expect(config.smartTurnEnabled, isTrue);
      expect(config.smartTurnThreshold, 0.5);
      expect(config.speculativeReopen, const Duration(milliseconds: 800));
      expect(config.incompleteDelay, const Duration(milliseconds: 600));
      expect(config.maxWait, const Duration(milliseconds: 2000));
    });
  });
}
