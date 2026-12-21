/// Transcript cleanup for the live voice pipeline.
library;

final _modelTag = RegExp(r'<\|[^|>]*\|>');
final _noiseTag = RegExp(
  r'\[(?:noise|music|silence|inaudible|unintelligible|blank_audio|applause|laughter|background(?:_noise)?|шум|музыка|тишина|неразборчиво|смех|аплодисменты)\]',
  caseSensitive: false,
);
final _parenNoise = RegExp(
  r'\((?:noise|music|silence|inaudible|unintelligible|шум|музыка|тишина|неразборчиво|смех)\)',
  caseSensitive: false,
);
final _speechish = RegExp(r'[A-Za-zА-Яа-яЁё0-9]');
final _spaces = RegExp(r'\s+');
final _bareNoise = RegExp(
  r'^(?:noise|music|silence|inaudible|unintelligible|blank_audio|applause|laughter|background(?:_noise)?|шум|музыка|тишина|неразборчиво|смех|аплодисменты)$',
  caseSensitive: false,
);

/// Removes model speaker tags and non-speech annotations from a raw ASR
/// transcript. Returns an empty string when nothing speakable remains, so
/// `[voice from user] <|speaker:0|> [noise]` never reaches the agent.
String sanitizeVoiceTranscript(String raw) {
  var text = raw
      .replaceAll(_modelTag, ' ')
      .replaceAll(_noiseTag, ' ')
      .replaceAll(_parenNoise, ' ');
  text = text.replaceAll(_spaces, ' ').trim();
  if (text.isEmpty || !_speechish.hasMatch(text)) return '';
  if (_bareNoise.hasMatch(text)) return '';
  return text;
}
