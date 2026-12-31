import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

import 'test_audio.dart';

void main() {
  group('countSpokenWords', () {
    test('counts unicode words and ignores punctuation-only transcripts', () {
      expect(countSpokenWords(''), 0);
      expect(countSpokenWords('   '), 0);
      expect(countSpokenWords('...?!'), 0);
      expect(countSpokenWords('—'), 0);
      expect(countSpokenWords('ага'), 1);
      expect(countSpokenWords('ага, ну'), 2);
      expect(countSpokenWords('stop'), 1);
      expect(countSpokenWords('tell me more'), 3);
      expect(countSpokenWords('повтори ещё раз'), 3);
      expect(countSpokenWords('  эм...  '), 1);
    });

    test('counts CJK syllables without spaces', () {
      expect(countSpokenWords('你好'), 2);
      expect(countSpokenWords('你好，世界'), 4);
      expect(countSpokenWords('こんにちは'), 5);
    });
  });

  group('decideInterruption', () {
    test('a short utterance is a false interruption (default 2 words)', () {
      expect(
        decideInterruption(
          suspended: true,
          transcript: 'ага',
          minInterruptionWords: 2,
        ),
        InterruptionDecision.falseInterruption,
      );
      expect(
        decideInterruption(
          suspended: true,
          transcript: '...',
          minInterruptionWords: 2,
        ),
        InterruptionDecision.falseInterruption,
      );
    });

    test('a real utterance drops the reply', () {
      expect(
        decideInterruption(
          suspended: true,
          transcript: 'подожди секунду',
          minInterruptionWords: 2,
        ),
        InterruptionDecision.realInterruption,
      );
      expect(
        decideInterruption(
          suspended: true,
          transcript: 'stop now',
          minInterruptionWords: 2,
        ),
        InterruptionDecision.realInterruption,
      );
    });

    test('E2 — nothing suspended means an ordinary turn', () {
      expect(
        decideInterruption(
          suspended: false,
          transcript: 'ага',
          minInterruptionWords: 2,
        ),
        InterruptionDecision.none,
      );
    });

    test('minInterruptionWords 0 disables the recovery (REG)', () {
      expect(
        decideInterruption(
          suspended: true,
          transcript: 'ага',
          minInterruptionWords: 0,
        ),
        InterruptionDecision.none,
      );
      expect(
        isRealInterruption('ага', minInterruptionWords: 0),
        isTrue,
      );
    });
  });

  group('resume audio preparation', () {
    test('tailPcm16 keeps at most the requested rewind', () {
      final pcm = pcm16(List<int>.generate(16000, (i) => i % 100));
      final tail = tailPcm16(pcm, ms: 600);
      expect(tail.length, 600 * 16 * 2);
      expect(tail, pcm.sublist(pcm.length - tail.length));
      expect(tailPcm16(pcm, ms: 0), isEmpty);
      final shorter = pcm16(List<int>.generate(100, (i) => i));
      expect(tailPcm16(shorter, ms: 600), shorter);
    });

    test('applyFadeIn ramps the first 10 ms from silence', () {
      final pcm = speechFrame(320, 12000);
      final view = ByteData.sublistView(pcm);
      final faded = applyFadeIn(pcm, ms: 10);
      final fadedView = ByteData.sublistView(faded);
      // The first sample is scaled to ~0, the sample past the ramp is intact.
      expect(fadedView.getInt16(0, Endian.little).abs(), lessThan(100));
      final rampSamples = 10 * 16; // 10 ms at 16 kHz
      expect(
        fadedView.getInt16((rampSamples + 4) * 2, Endian.little),
        view.getInt16((rampSamples + 4) * 2, Endian.little),
      );
      expect(faded.length, pcm.length);
      // The ramp is monotonic in magnitude for a constant-amplitude tone.
      expect(
        fadedView.getInt16(rampSamples ~/ 2 * 2, Endian.little).abs(),
        greaterThan(fadedView.getInt16(2, Endian.little).abs()),
      );
    });

    test('applyFadeIn tolerates empty and tiny buffers', () {
      expect(applyFadeIn(Uint8List(0), ms: 10), isEmpty);
      final one = pcm16([100]);
      expect(applyFadeIn(one, ms: 10), one);
      expect(applyFadeIn(one, ms: 0), one);
    });
  });
}
