// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Splits [text] into sentence-sized TTS chunks for pipelined playback.
///
/// The first chunk is synthesized and starts playing while the remaining
/// chunks are synthesized behind it, so the time to first sound is the
/// synthesis time of one short sentence instead of the whole message.
/// Sentences are merged greedily up to [minChars] (never past [maxChars]);
/// a single sentence longer than [maxChars] is split at the last whitespace
/// (or punctuation) that fits.
List<String> splitSpeechChunks(
  String text, {
  int minChars = 70,
  int maxChars = 220,
}) {
  final normalized = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (normalized.isEmpty) return const [];
  if (normalized.length <= maxChars) return [normalized];

  final sentences = _sentences(normalized);
  final chunks = <String>[];
  var current = '';
  for (final sentence in sentences) {
    if (sentence.length > maxChars) {
      if (current.isNotEmpty) {
        chunks.add(current);
        current = '';
      }
      chunks.addAll(_splitLong(sentence, maxChars));
      continue;
    }
    if (current.isEmpty) {
      current = sentence;
      continue;
    }
    if (current.length < minChars &&
        current.length + 1 + sentence.length <= maxChars) {
      current = '$current $sentence';
      continue;
    }
    chunks.add(current);
    current = sentence;
  }
  if (current.isNotEmpty) chunks.add(current);
  return chunks;
}

/// Splits on sentence terminators followed by whitespace, keeping the
/// terminator with its sentence.
List<String> _sentences(String text) {
  final sentences = <String>[];
  var start = 0;
  for (var i = 0; i < text.length; i++) {
    final code = text.codeUnitAt(i);
    final terminator =
        code == 0x2E /* . */ ||
        code == 0x21 /* ! */ ||
        code == 0x3F /* ? */ ||
        code == 0x2026 /* … */ ||
        code == 0x3B /* ; */;
    if (!terminator) continue;
    // Consume a run of terminators (?! / ...) and trailing quotes/brackets.
    var end = i + 1;
    while (end < text.length &&
        (text.codeUnitAt(end) == 0x2E ||
            text.codeUnitAt(end) == 0x21 ||
            text.codeUnitAt(end) == 0x3F ||
            text.codeUnitAt(end) == 0x2026 ||
            text.codeUnitAt(end) == 0x22 ||
            text.codeUnitAt(end) == 0x27 ||
            text.codeUnitAt(end) == 0xBB ||
            text.codeUnitAt(end) == 0x29)) {
      end++;
    }
    if (end >= text.length || text.codeUnitAt(end) == 0x20) {
      final sentence = text.substring(start, end).trim();
      if (sentence.isNotEmpty) sentences.add(sentence);
      start = end;
      i = end - 1;
    }
  }
  final tail = text.substring(start).trim();
  if (tail.isNotEmpty) sentences.add(tail);
  return sentences;
}

/// Splits one over-long sentence into pieces of at most [maxChars], cutting
/// at the last whitespace (else hard-cut) so no chunk is dropped.
List<String> _splitLong(String sentence, int maxChars) {
  final pieces = <String>[];
  var rest = sentence.trim();
  while (rest.length > maxChars) {
    var cut = rest.lastIndexOf(' ', maxChars);
    if (cut < maxChars ~/ 2) cut = maxChars;
    final piece = rest.substring(0, cut).trim();
    if (piece.isNotEmpty) pieces.add(piece);
    rest = rest.substring(cut).trim();
  }
  if (rest.isNotEmpty) pieces.add(rest);
  return pieces;
}
