import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

void main() {
  group('sanitizeSpeechText', () {
    test('replaces ellipsis and three dots with a comma pause', () {
      expect(sanitizeSpeechText('Ну... я не знаю…'), 'Ну, я не знаю');
    });

    test('strips markdown bold, code ticks, links and bullets', () {
      expect(
        sanitizeSpeechText('**Важно**: `foo` и [сайт](https://example.com)'),
        'Важно: foo и сайт',
      );
      expect(sanitizeSpeechText('- один\n- два'), 'один, два');
    });

    test('keeps plain sentences and collapses whitespace', () {
      expect(
        sanitizeSpeechText('  Привет!   Как дела?  '),
        'Привет! Как дела?',
      );
    });

    test('empty and punctuation-only input becomes empty', () {
      expect(sanitizeSpeechText('   '), '');
      expect(sanitizeSpeechText('...'), '');
      expect(sanitizeSpeechText('.'), '');
      expect(sanitizeSpeechText(' . '), '');
    });

    test('preserves BlueTTS emotion and vocal-cue meta-tags', () {
      expect(
        sanitizeSpeechText(
          '[excited] Great news! [laugh] [warm] Glad that worked.',
        ),
        '[excited] Great news! [laugh] [warm] Glad that worked.',
      );
      expect(
        sanitizeSpeechText(
          '[neutral] [serious] [sad] [sigh] [cry]',
        ),
        '[neutral] [serious] [sad] [sigh] [cry]',
      );
    });
  });
}
