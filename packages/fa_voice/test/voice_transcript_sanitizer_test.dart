import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

void main() {
  test('drops speaker tags and non-speech annotations', () {
    expect(sanitizeVoiceTranscript('[noise]'), '');
    expect(sanitizeVoiceTranscript('<|speaker:0|> [noise]'), '');
    expect(sanitizeVoiceTranscript('(music) [silence]'), '');
    expect(sanitizeVoiceTranscript('...'), '');
    expect(sanitizeVoiceTranscript('шум'), '');
  });

  test('keeps real speech after stripping model tags and noise tokens', () {
    expect(
      sanitizeVoiceTranscript('<|speaker:0|> Привет, как дела?'),
      'Привет, как дела?',
    );
    expect(sanitizeVoiceTranscript('[noise] Привет [music]'), 'Привет');
  });
}
