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
  // `поздороваюсь`, `собоями` vs `с обоими`).
  if (voiceSpeechSimilarity(a, b) >= 0.42) return true;
  return false;
}
