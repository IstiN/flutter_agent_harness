import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

void main() {
  group('EndOfTurnDetector', () {
    test('does not end without speech', () {
      final d = EndOfTurnDetector();
      expect(d.shouldEndTurn(const Duration(seconds: 10)), isFalse);
      expect(d.partialTranscript, isEmpty);
    });

    test('base silence ends after last speech', () {
      final d = EndOfTurnDetector();
      d.noteSpeech(const Duration(milliseconds: 100));
      expect(d.shouldEndTurn(const Duration(milliseconds: 600)), isFalse);
      expect(d.shouldEndTurn(const Duration(milliseconds: 700)), isTrue);
    });

    test('incomplete phrase extends the silence window', () {
      final d = EndOfTurnDetector();
      d.noteSpeech(Duration.zero);
      d.updatePartialTranscript('посмотри в файле и');
      expect(d.partialTranscript, 'посмотри в файле и');
      expect(d.isIncompletePhrase('посмотри в файле и'), isTrue);
      expect(d.isIncompletePhrase('посмотри в файле и,'), isTrue);
      expect(d.isIncompletePhrase('посмотри в файле и...'), isTrue);
      expect(d.isIncompletePhrase('посмотри в файле и.'), isFalse);
      expect(d.effectiveSilence, const Duration(milliseconds: 1400));
      expect(d.shouldEndTurn(const Duration(milliseconds: 800)), isFalse);
      expect(d.shouldEndTurn(const Duration(milliseconds: 1400)), isTrue);
      d.updatePartialTranscript('');
      expect(d.effectiveSilence, const Duration(milliseconds: 600));
      d.reset();
      expect(d.shouldEndTurn(const Duration(seconds: 10)), isFalse);
    });

    test('handles punctuation-only and English/unknown endings', () {
      final d = EndOfTurnDetector();
      expect(d.isIncompletePhrase(''), isFalse);
      expect(d.isIncompletePhrase('   '), isFalse);
      expect(d.isIncompletePhrase('и...'), isTrue);
      expect(d.isIncompletePhrase('...'), isTrue);
      expect(d.isIncompletePhrase('and'), isTrue);
      expect(d.isIncompletePhrase('посмотри в файле и'), isTrue);
      expect(d.isIncompletePhrase('done'), isFalse);
      expect(d.isIncompletePhrase('что?'), isFalse);
      expect(d.isIncompletePhrase('!'), isFalse);
      expect(d.isIncompletePhrase('—'), isTrue);
      expect(d.isIncompletePhrase('!!!'), isFalse);
      expect(d.isIncompletePhrase('слово —'), isTrue);
    });

    test('custom config is honoured', () {
      final d = EndOfTurnDetector(
        config: const EndOfTurnConfig(
          baseSilence: Duration(milliseconds: 100),
          extendedSilence: Duration(milliseconds: 200),
        ),
      );
      d.noteSpeech(Duration.zero);
      expect(d.shouldEndTurn(const Duration(milliseconds: 100)), isTrue);
      d.updatePartialTranscript('and');
      expect(d.effectiveSilence, const Duration(milliseconds: 200));
    });
  });
}
