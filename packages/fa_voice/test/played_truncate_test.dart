import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

void main() {
  // 10 chars/s so the arithmetic is exact: the whole 30-char sentence set is
  // 3000 ms of audio, one sentence is 800/1200 ms.
  const rate = 10;
  const sent = 'One two. Three four. Five six.';

  group('truncateAssistantToPlayed', () {
    test('cuts on a sentence boundary matching playedMs', () {
      final first = truncateAssistantToPlayed(
        sent,
        playedMs: 1000,
        charsPerSecond: rate,
      );
      expect(first.heard, 'One two.');
      expect(first.unheard, 'Three four. Five six.');
      expect(first.truncated, isTrue);
      expect(first.fullyPlayed, isFalse);
      expect(first.sent, sent);

      final second = truncateAssistantToPlayed(
        sent,
        playedMs: 2100,
        charsPerSecond: rate,
      );
      expect(second.heard, 'One two. Three four.');
      expect(second.unheard, 'Five six.');
    });

    test('a fully played reply is never truncated', () {
      final full = truncateAssistantToPlayed(
        sent,
        playedMs: 3000,
        charsPerSecond: rate,
      );
      expect(full.heard, sent);
      expect(full.unheard, isEmpty);
      expect(full.fullyPlayed, isTrue);
      expect(full.truncated, isFalse);

      final pastEnd = truncateAssistantToPlayed(
        sent,
        playedMs: 9999,
        charsPerSecond: rate,
      );
      expect(pastEnd.fullyPlayed, isTrue);
      // E4 — playedMs past the duration is clamped.
      expect(pastEnd.playedMs, 3000);
    });

    test('mid-sentence playback falls back to a word boundary', () {
      final partial = truncateAssistantToPlayed(
        sent,
        playedMs: 500,
        charsPerSecond: rate,
      );
      expect(partial.heard, 'One');
      expect(partial.unheard, 'two. Three four. Five six.');
    });

    test('nothing played means nothing was heard', () {
      final none = truncateAssistantToPlayed(
        sent,
        playedMs: 0,
        charsPerSecond: rate,
      );
      expect(none.heard, isEmpty);
      expect(none.unheard, sent);
      expect(none.truncated, isTrue);
    });

    test('a single long word is never split mid-word', () {
      final long = truncateAssistantToPlayed(
        'Supercalifragilistic',
        playedMs: 100,
        charsPerSecond: rate,
      );
      expect(long.heard, isEmpty);
      expect(long.unheard, 'Supercalifragilistic');
    });

    test('decimal points are not sentence ends', () {
      final text = 'Версия 1.5 готова. Дальше';
      final cut = truncateAssistantToPlayed(
        text,
        playedMs: 600,
        charsPerSecond: rate,
      );
      // 6 chars heard: "Версия" — the "1.5" is not a sentence boundary.
      expect(cut.heard, 'Версия');
      expect(cut.unheard, '1.5 готова. Дальше');
    });

    test('empty text yields an empty truncation', () {
      final empty = truncateAssistantToPlayed('', playedMs: 500);
      expect(empty.heard, isEmpty);
      expect(empty.unheard, isEmpty);
      expect(empty.truncated, isFalse);
      expect(empty.toJson()['truncated'], isFalse);
    });

    test('CJK sentence ends are boundaries too', () {
      final text = '你好世界。再见';
      final cut = truncateAssistantToPlayed(
        text,
        playedMs: 500,
        charsPerSecond: rate,
      );
      expect(cut.heard, '你好世界。');
      expect(cut.unheard, '再见');
    });
  });
}
