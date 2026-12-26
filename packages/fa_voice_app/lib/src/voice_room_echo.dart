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
String stripLeadingVoiceEcho(String transcript, Iterable<String> spokenTexts) {
  final raw = transcript.trim();
  final words = raw
      .split(RegExp(r'\s+'))
      .where((word) => word.isNotEmpty)
      .toList(growable: false);
  if (words.isEmpty) return '';
  var bestRemainder = raw;
  var found = false;
  for (final spoken in spokenTexts) {
    final tokens = normalizeVoiceSpeech(
      spoken,
    ).split(' ').where((token) => token.isNotEmpty).toList(growable: false);
    if (tokens.isEmpty) continue;
    var spokenPos = 0;
    var lastMatchedWord = -1;
    var matchedWords = 0;
    var matchedChars = 0;
    for (var wi = 0; wi < words.length && spokenPos < tokens.length; wi++) {
      final word = compactVoiceSpeech(words[wi]);
      if (word.isEmpty) continue;
      var consumed = 0;
      // Allow the ASR to split one spoken word into two transcript words
      // (_echoWordMatches pair) and to drop a few spoken tokens, but never
      // skip over the user's own words: the echo must be a contiguous
      // prefix of the transcript, otherwise we would chop real speech.
      for (
        var skip = 0;
        skip <= 4 && spokenPos + skip < tokens.length;
        skip++
      ) {
        final single = tokens[spokenPos + skip];
        if (_echoWordMatches(word, single)) {
          consumed = skip + 1;
          break;
        }
        if (spokenPos + skip + 1 < tokens.length &&
            _echoWordMatches(word, single + tokens[spokenPos + skip + 1])) {
          consumed = skip + 2;
          break;
        }
      }
      if (consumed == 0) break;
      spokenPos += consumed;
      lastMatchedWord = wi;
      matchedWords++;
      matchedChars += word.length;
    }
    if (matchedWords == 0 || (matchedWords < 2 && matchedChars < 6)) {
      continue;
    }
    found = true;
    final remainder = lastMatchedWord + 1 < words.length
        ? words.sublist(lastMatchedWord + 1).join(' ').trim()
        : '';
    if (remainder.isEmpty) return '';
    if (remainder.length < bestRemainder.length) bestRemainder = remainder;
  }
  return found ? bestRemainder : raw;
}

bool _echoWordMatches(String word, String spokenToken) {
  if (word.isEmpty || spokenToken.isEmpty) return false;
  if (word == spokenToken) return true;
  if (word.length < 2 || spokenToken.length < 2) return false;
  if (word.length >= 3 &&
      spokenToken.length >= 3 &&
      (word.startsWith(spokenToken) || spokenToken.startsWith(word))) {
    return true;
  }
  return voiceSpeechSimilarity(word, spokenToken) >= 0.6;
}

/// Whether [userPart] (already stripped of self-echo) looks like a real user
/// barge-in worth stopping the agent for, instead of a short ASR/echo
/// mismatch or background noise. [pending] is the previous partial's compact
/// user text — a short suffix must persist/expand on the next partial.
bool looksLikeUserBargeIn(String userPart, {String? pending}) {
  final normalized = normalizeVoiceSpeech(userPart);
  if (normalized.isEmpty) return false;
  final words = normalized.split(' ').where((w) => w.isNotEmpty).toSet();
  const commands = {
    'стоп',
    'хватит',
    'подожди',
    'погоди',
    'продолжай',
    'замолчи',
    'тихо',
    'стой',
    'stop',
    'wait',
    'continue',
    'hold',
    'cancel',
  };
  if (words.any(commands.contains)) return true;
  final compact = compactVoiceSpeech(userPart);
  if (compact.length >= 18) return true;
  if (pending != null &&
      compact.length >= 6 &&
      (compact == pending || compact.startsWith(pending))) {
    return true;
  }
  return false;
}
