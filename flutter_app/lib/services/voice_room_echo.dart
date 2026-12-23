// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// Normalizes spoken text for echo matching: lowercase, letters/digits only,
/// single spaces between words.
String normalizeVoiceSpeech(String text) =>
    text.toLowerCase().replaceAll(RegExp(r'[^a-z0-9а-яё]+'), ' ').trim();

/// Compact form without spaces — ASR often splits/mangles a spoken word
/// (`поздороваюсь` → `по здоровой`), so word-boundary matching is not enough.
String compactVoiceSpeech(String text) =>
    normalizeVoiceSpeech(text).replaceAll(' ', '');

/// Character bigram Dice coefficient over compact strings (0..1).
double voiceSpeechSimilarity(String a, String b) {
  final ca = compactVoiceSpeech(a);
  final cb = compactVoiceSpeech(b);
  if (ca.isEmpty || cb.isEmpty) return 0;
  if (ca == cb) return 1;
  if (ca.length < 2 || cb.length < 2) {
    return ca.contains(cb) || cb.contains(ca) ? 1 : 0;
  }
  final bigrams = <String, int>{};
  for (var i = 0; i < ca.length - 1; i++) {
    final gram = ca.substring(i, i + 2);
    bigrams[gram] = (bigrams[gram] ?? 0) + 1;
  }
  var overlap = 0;
  for (var i = 0; i < cb.length - 1; i++) {
    final gram = cb.substring(i, i + 2);
    final count = bigrams[gram] ?? 0;
    if (count > 0) {
      overlap++;
      bigrams[gram] = count - 1;
    }
  }
  final total = (ca.length - 1) + (cb.length - 1);
  return total == 0 ? 0 : 2 * overlap / total;
}

/// Whether a live/final transcript is an acoustic echo of [spoken] (another
/// agent's TTS picked up by the microphone). Tolerates ASR word-splitting
/// errors like `Сейчас по здоро` for `Сейчас поздороваюсь…`.
bool looksLikeSpokenEcho(String transcript, String spoken) {
  final a = compactVoiceSpeech(transcript);
  final b = compactVoiceSpeech(spoken);
  if (a.length < 3 || b.isEmpty) return false;
  if (b.contains(a) || a.contains(b)) return true;
  // Common prefix ratio handles a partial word cut (`сейчаспоздоро`).
  final minLen = a.length < b.length ? a.length : b.length;
  var prefix = 0;
  while (prefix < minLen && a.codeUnitAt(prefix) == b.codeUnitAt(prefix)) {
    prefix++;
  }
  if (minLen >= 4 && prefix / minLen >= 0.55) return true;
  // Fuzzy similarity handles garbled recognition (`по здоровой` vs
  // `поздороваюсь`, `собоями` vs `с обоими`). When the transcript is a
  // partial prefix of a long spoken sentence, compare against the matching
  // spoken prefix instead of the whole (long) line.
  final bForSimilarity = a.length < b.length
      ? b.substring(0, a.length + 8 < b.length ? a.length + 8 : b.length)
      : b;
  if (voiceSpeechSimilarity(a, bForSimilarity) >= 0.42) return true;
  return false;
}

/// Removes a leading acoustic-echo fragment of any of [spokenTexts] from
/// [transcript], keeping the actual user words that follow it.
///
/// Playback continues during an interruption, so the live STT may transcribe
/// a mix of the agent's own speech and the user's phrase. The whole spoken
/// line is kept only when nothing distinct remains.
String stripLeadingVoiceEcho(
  String transcript,
  Iterable<String> spokenTexts,
) {
  final spoken = spokenTexts
      .map((text) => compactVoiceSpeech(text))
      .where((text) => text.length >= 2)
      .toList(growable: false);
  if (spoken.isEmpty) return transcript;
  final original = transcript
      .trim()
      .split(RegExp(r'\s+'))
      .where((word) => word.isNotEmpty)
      .toList(growable: false);
  if (original.isEmpty) return '';
  final a = original.map(compactVoiceSpeech).join();
  if (a.isEmpty) return '';
  var bestEchoChars = 0;
  for (final line in spoken) {
    final limit = a.length + 12 < line.length ? a.length + 12 : line.length;
    final b = line.substring(0, limit);
    var prev = List<int>.generate(b.length + 1, (j) => j);
    var bestForLine = 0;
    for (var i = 1; i <= a.length; i++) {
      final cur = List<int>.filled(b.length + 1, 0);
      cur[0] = i;
      var rowMin = i;
      for (var j = 1; j <= b.length; j++) {
        final cost = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1;
        final del = prev[j] + 1;
        final ins = cur[j - 1] + 1;
        final sub = prev[j - 1] + cost;
        var v = del < ins ? del : ins;
        if (sub < v) v = sub;
        cur[j] = v;
        if (v < rowMin) rowMin = v;
      }
      final threshold = i < 8 ? 1 : (i ~/ 40 > 2 ? i ~/ 40 : 2);
      if (rowMin <= threshold && i > bestForLine) bestForLine = i;
      prev = cur;
    }
    if (bestForLine > bestEchoChars) bestEchoChars = bestForLine;
  }
  if (bestEchoChars < 2) return transcript;
  var consumed = 0;
  var removeWords = 0;
  for (var i = 0; i < original.length; i++) {
    consumed += compactVoiceSpeech(original[i]).length;
    if (consumed <= bestEchoChars) {
      removeWords = i + 1;
    } else {
      break;
    }
  }
  if (removeWords == 0) return transcript;
  return original.skip(removeWords).join(' ').trim();
}
