import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

Duration _ms(int value) => Duration(milliseconds: value);

void main() {
  group('progressive_transcript (AC4)', () {
    test('splits fixed + active and freezes only on a stable sentence end', () {
      final t = ProgressiveTranscript();
      expect(t.isEmpty, isTrue);
      expect(t.fixedText, isEmpty);
      expect(t.activeText, isEmpty);

      t.update('Привет', timestamp: _ms(0));
      expect(t.fixedText, isEmpty);
      expect(t.activeText, 'Привет');
      expect(t.text, 'Привет');

      // A sentence end appears, but it is not stable yet.
      t.update('Привет, как дела?', timestamp: _ms(100));
      expect(t.fixedText, isEmpty, reason: 'stability window not elapsed');
      expect(t.activeText, 'Привет, как дела?');

      // Unchanged text after stabilityWindow (400 ms) freezes the sentence.
      t.update('Привет, как дела?', timestamp: _ms(520));
      expect(t.fixedText, 'Привет, как дела?');
      expect(t.activeText, isEmpty);
      expect(t.text, 'Привет, как дела?');

      // The tail keeps growing and changing arbitrarily.
      // The tail keeps growing and changes arbitrarily; the separator between
      // the frozen prefix and the tail is kept verbatim.
      t.update('Привет, как дела? Расскажи', timestamp: _ms(600));
      expect(t.activeText, ' Расскажи');
      t.update('Привет, как дела? Расскажи мне', timestamp: _ms(700));
      expect(t.fixedText, 'Привет, как дела?');
      expect(t.activeText, ' Расскажи мне');
      expect(t.text, 'Привет, как дела? Расскажи мне');
    });

    test('fixedText never shrinks and never changes once committed', () {
      final t = ProgressiveTranscript();
      t.update('Первое предложение.', timestamp: _ms(0));
      t.update('Первое предложение.', timestamp: _ms(500));
      expect(t.fixedText, 'Первое предложение.');
      final frozen = t.fixedText;
      // The recognizer "revises" the frozen prefix: the UI keeps it.
      final shown = t.update('Первое предложение! Второе', timestamp: _ms(600));
      expect(t.fixedText, frozen);
      expect(shown, startsWith(frozen));
      t.update('Первое предложение. Второе', timestamp: _ms(700));
      expect(t.fixedText, frozen);
      expect(t.activeText.trim(), 'Второе');
      expect(t.text, '$frozen Второе');
      t.update('', timestamp: _ms(800));
      expect(t.fixedText, frozen, reason: 'an empty partial never unfreezes');
      expect(t.activeText, isEmpty);
      expect(t.text, frozen);
    });

    test('a full stop inside a number is not a sentence boundary', () {
      final t = ProgressiveTranscript()..update('Версия 1.', timestamp: _ms(0));
      t.update('Версия 1.', timestamp: _ms(500));
      expect(
        t.fixedText,
        isEmpty,
        reason: '"1." followed by a digit is mid-word, not a sentence end',
      );
      t.update('Версия 1.5 готова.', timestamp: _ms(900));
      t.update('Версия 1.5 готова.', timestamp: _ms(1400));
      expect(t.fixedText, 'Версия 1.5 готова.');
    });

    test('the 15 s window slides on sentence boundaries', () {
      final t = ProgressiveTranscript();
      var now = 0;
      var spoken = '';
      // Speak without any sentence end for longer than the 15 s window.
      for (final word in ['раз', 'два', 'три', 'четыре', 'пять']) {
        spoken += '$word ';
        for (var i = 0; i < 80; i++) {
          now += 50;
          t.update(spoken, timestamp: _ms(now));
        }
      }
      expect(t.fixedText, isNotEmpty, reason: 'window must slide forward');
      // The frozen part never ends mid-word: only complete words are frozen.
      for (final word in t.fixedText.trim().split(RegExp(r'\s+'))) {
        expect(
          ['раз', 'два', 'три', 'четыре', 'пять'],
          contains(word),
          reason: 'never split a word: "$word"',
        );
      }
      // The split is a pure boundary: fixed + active == the whole utterance.
      expect(t.text, spoken);
      expect(t.activeText, isNotEmpty, reason: 'the tail stays active');
    });

    test(
      'the 15 s window prefers a sentence boundary over a word boundary',
      () {
        final t = ProgressiveTranscript();
        var now = 0;
        const first = 'Первое длинное предложение тут. ';
        const second = 'второе предложение без конца ';
        final spoken = '$first$second';
        for (var i = 0; i < 400; i++) {
          now += 50;
          t.update(spoken, timestamp: _ms(now));
        }
        expect(t.fixedText, first, reason: 'slides at the sentence boundary');
        expect(t.activeText, second.trimLeft());
      },
    );

    test('a single over-long word is never split', () {
      final t = ProgressiveTranscript(maxWindow: _ms(1000));
      final word = 'а' * 200;
      Duration now = Duration.zero;
      for (var i = 0; i < 40; i++) {
        now += _ms(50);
        t.update(word, timestamp: now);
      }
      expect(t.fixedText, isEmpty);
      expect(t.activeText, word);
    });

    test('E6: empty partial keeps the frozen prefix; reset starts over', () {
      final t = ProgressiveTranscript();
      t.update('Готово.', timestamp: _ms(0));
      t.update('Готово.', timestamp: _ms(500));
      expect(t.fixedText, 'Готово.');
      expect(t.update('', timestamp: _ms(600)), 'Готово.');
      expect(t.activeText, isEmpty);
      // The final prompt is the STT final, not the frozen display split.
      t.reset();
      expect(t.isEmpty, isTrue);
      expect(t.fixedText, isEmpty);
      expect(t.text, isEmpty);
    });

    test('stability window and max window are configurable', () {
      final t = ProgressiveTranscript(
        stabilityWindow: _ms(100),
        maxWindow: _ms(500),
      );
      t.update('Да.', timestamp: _ms(0));
      t.update('Да.', timestamp: _ms(100));
      expect(t.fixedText, 'Да.');
      var now = 100;
      var spoken = 'Да. ';
      for (var i = 0; i < 10; i++) {
        spoken += 'слово$i ';
        for (var j = 0; j < 5; j++) {
          now += 50;
          t.update(spoken, timestamp: _ms(now));
        }
      }
      expect(t.fixedText, startsWith('Да. '));
      expect(t.fixedText.length, greaterThan(3));
      expect(t.text, spoken);
    });
  });
}
