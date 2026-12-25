// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Normalizes assistant text before TTS.
///
/// Models emit Markdown and punctuation that TTS engines read literally:
/// `...` / `…` is pronounced as "dot dot dot" or an odd pause, `**bold**`
/// and backticks are spoken as symbols, and bullet lines arrive with
/// newlines. Keep the words, turn structural markers into short pauses.
library;

/// Returns [raw] with Markdown markers and ellipses normalized for speech.
String sanitizeSpeechText(String raw) {
  var text = raw;
  if (text.trim().isEmpty) return '';
  text = text.replaceAll(RegExp(r'```[\s\S]*?```'), ' ');
  text = text.replaceAllMapped(
    RegExp(r'!?\[([^\]]*)\]\([^)]*\)'),
    (match) => match.group(1) ?? '',
  );
  text = text.replaceAllMapped(
    RegExp(r'`([^`]*)`'),
    (match) => match.group(1) ?? '',
  );
  text = text.replaceAllMapped(
    RegExp(r'(\*\*|__|~~)(.*?)\1'),
    (match) => match.group(2) ?? '',
  );
  text = text.replaceAllMapped(
    RegExp(r'(?<!\w)[*_](\S[^*_\n]*?)[*_](?!\w)'),
    (match) => match.group(1) ?? '',
  );
  text = text.replaceAll(RegExp(r'^\s*[-*•]\s+', multiLine: true), '');
  text = text.replaceAll(RegExp(r'\.{3,}|…'), ', ');
  text = text.replaceAll(RegExp(r'\s*\n+\s*'), ', ');
  text = text.replaceAll(RegExp(r'[ \t]+'), ' ');
  text = text.replaceAllMapped(RegExp(r'\s+([,.;:!?])'), (m) => m[1]!);
  text = text.replaceAll(RegExp(r',\s*,'), ',');
  text = text.replaceAll(RegExp(r'^[\s,;:]+'), '');
  text = text.replaceAll(RegExp(r'[\s,;:]+$'), '');
  // A lone punctuation fragment (the streaming chunker can split `...`
  // into separate `.` deltas) has no words to speak — skip it instead of
  // letting TTS pronounce the mark itself («точка», «этон»).
  if (!RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(text)) return '';
  return text.trim();
}
