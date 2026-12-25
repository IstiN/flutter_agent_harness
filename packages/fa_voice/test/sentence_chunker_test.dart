import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

void main() {
  group('SentenceChunker', () {
    test('emits complete sentences and keeps the tail buffered', () {
      final c = SentenceChunker();
      expect(c.add(''), isEmpty);
      expect(c.add('Привет'), isEmpty);
      expect(c.add(' мир. Как'), ['Привет мир.']);
      expect(c.pending, ' Как');
      expect(c.add(' дела?'), ['Как дела?']);
      expect(c.flush(), isNull);
    });

    test('splits on newline and terminal punctuation', () {
      final c = SentenceChunker();
      expect(c.add('one\ntwo! three。four？'), [
        'one',
        'two!',
        'three。',
        'four？',
      ]);
    });

    test('does not split decimals or abbreviations', () {
      final c = SentenceChunker();
      expect(c.add('pi is 3.14 and J. Smith.'), ['pi is 3.14 and J. Smith.']);
      expect(c.flush(), isNull);
    });

    test('hard-splits long text at whitespace or the limit', () {
      final c = SentenceChunker(maxChunkChars: 10);
      expect(c.add('alpha beta'), isEmpty);
      expect(c.add(' gamma'), ['alpha beta']);
      expect(c.flush(), 'gamma');
      final noSpace = SentenceChunker(maxChunkChars: 4);
      expect(noSpace.add('abcdefgh'), ['abcd']);
      expect(noSpace.flush(), 'efgh');
    });

    test('flush returns remaining text and clear drops it', () {
      final c = SentenceChunker();
      c.add('tail');
      expect(c.pending, 'tail');
      expect(c.flush(), 'tail');
      expect(c.flush(), isNull);
      c.add('drop me');
      c.clear();
      expect(c.pending, isEmpty);
      expect(c.flush(), isNull);
    });
  });
  test('strips a stray leading m<digits> marker from speech', () {
    final c = SentenceChunker();
    final out = c.add('m78 Больше всего люблю код.');
    expect(out, ['Больше всего люблю код.']);
    expect(c.add('m65 Вторая фраза.'), ['Вторая фраза.']);
    expect(c.add('[m12] Третья фраза.'), ['Третья фраза.']);
    expect(c.add('<M9> Четвёртая фраза.'), ['Четвёртая фраза.']);
  });
  test('keeps legitimate M4 / M12 product names', () {
    final c = SentenceChunker();
    expect(c.add('M4 Mac mini starts at \$599.'), [
      'M4 Mac mini starts at \$599.',
    ]);
    expect(c.add('M12 bolts are metric.'), ['M12 bolts are metric.']);
    final out = c.flush();
    expect(out, isNull);
  });
  test('long sentence splits at a clause boundary after the soft limit', () {
    final c = SentenceChunker(softChunkChars: 20);
    final out = c.add(
      'Первая часть довольно длинная, вторая часть тоже длинная, и третья.',
    );
    expect(out, [
      'Первая часть довольно длинная,',
      'вторая часть тоже длинная,',
      'и третья.',
    ]);
  });
}
