/// Played-audio truncation of an assistant reply.
///
/// Mirrors OpenAI Realtime `conversation.item.truncate`: the model history must
/// never contain text for audio that was never played. The player reports how
/// many milliseconds of the current reply actually reached the speaker
/// (`playedMs`); the reply text is cut at the sentence — or, failing that,
/// word — boundary matching that position. The user's [PlayedAudioTruncation.heard]
/// prefix is what history may keep, [PlayedAudioTruncation.unheard] is the
/// remainder (the only part an interruption decorator may describe).
///
/// Clock-free and pure Dart so hosts and tests drive it deterministically.
library;

/// Speaking rate assumed when the caller has no measured segment timing.
///
/// ~840 characters per minute: a normal conversational pace for both Cyrillic
/// and Latin text at 16 kHz speech rates used by the TTS edges.
const int playedDefaultCharsPerSecond = 14;

/// Result of truncating an assistant reply to the audio actually played.
final class PlayedAudioTruncation {
  /// Creates a truncation result.
  const PlayedAudioTruncation({
    required this.sent,
    required this.heard,
    required this.unheard,
    required this.playedMs,
  });

  /// The full reply text the model produced (what TTS was asked to speak).
  final String sent;

  /// The prefix that was actually heard (sentence/word boundary aligned).
  final String heard;

  /// The remainder the user never heard; empty when the whole reply played.
  final String unheard;

  /// Milliseconds of audio the player reported as played (clamped to the
  /// estimated duration of [sent]).
  final int playedMs;

  /// Whether any part of the reply stayed unheard.
  bool get truncated => unheard.trim().isNotEmpty;

  /// Whether the whole reply was played; such a turn is never truncated.
  bool get fullyPlayed => !truncated;

  /// Machine-readable form for logs and archive events.
  Map<String, Object?> toJson() => {
    'playedMs': playedMs,
    'sentChars': sent.length,
    'heardChars': heard.length,
    'unheardChars': unheard.length,
    'truncated': truncated,
  };

  @override
  String toString() =>
      'PlayedAudioTruncation(playedMs: $playedMs, heard: '
      '${heard.length}/${sent.length} chars, truncated: $truncated)';
}

/// Truncates [sent] to the text that was spoken within [playedMs] of playback.
///
/// The estimated heard position is `playedMs / 1000 * charsPerSecond`
/// characters; the cut is then snapped back to the last sentence end at or
/// before that position, or — when the sentence is still in flight — to the
/// last word boundary. A reply whose played audio covers the whole text is
/// returned unchanged ([PlayedAudioTruncation.fullyPlayed]); a `playedMs` past
/// the estimated duration is clamped (edge case E4).
PlayedAudioTruncation truncateAssistantToPlayed(
  String sent, {
  required int playedMs,
  int charsPerSecond = playedDefaultCharsPerSecond,
}) {
  final text = sent;
  final rate = charsPerSecond < 1 ? playedDefaultCharsPerSecond : charsPerSecond;
  final clampedPlayedMs = playedMs < 0 ? 0 : playedMs;
  final trimmedRight = text.trimRight();
  if (trimmedRight.isEmpty) {
    return PlayedAudioTruncation(
      sent: sent,
      heard: '',
      unheard: '',
      playedMs: clampedPlayedMs,
    );
  }
  final estimatedTotalMs = (trimmedRight.length * 1000 / rate).round();
  if (estimatedTotalMs > 0 && clampedPlayedMs >= estimatedTotalMs) {
    // E4 — playback ended at or past the truncation boundary: clamp.
    return PlayedAudioTruncation(
      sent: sent,
      heard: trimmedRight,
      unheard: '',
      playedMs: estimatedTotalMs,
    );
  }
  final heardChars = (clampedPlayedMs * rate / 1000).round();
  final cut = _boundaryAt(trimmedRight, heardChars);
  final heard = trimmedRight.substring(0, cut).trimRight();
  final unheard = trimmedRight.substring(cut).trimLeft();
  return PlayedAudioTruncation(
    sent: sent,
    heard: heard,
    unheard: unheard,
    playedMs: clampedPlayedMs,
  );
}

/// Index in [text] (≤ [limit]) that ends a complete sentence, else the last
/// word boundary at or before [limit]; 0 when nothing meaningful was heard.
int _boundaryAt(String text, int limit) {
  if (limit <= 0) return 0;
  if (limit >= text.length) return text.length;
  var sentenceEnd = -1;
  for (final match in _sentenceEnd.allMatches(text)) {
    final end = match.end;
    if (end > limit) break;
    // "1.5" is not a sentence end: the punctuation must be followed by a
    // boundary, unless it is the end of the text — CJK terminators close a
    // sentence without a space.
    if (end < text.length &&
        !_space.hasMatch(text[end]) &&
        !_cjkTerminator.hasMatch(text.substring(match.start, match.end))) {
      continue;
    }
    sentenceEnd = end;
  }
  if (sentenceEnd > 0) {
    var cut = sentenceEnd;
    while (cut < text.length && _space.hasMatch(text[cut])) {
      cut++;
    }
    return cut;
  }
  // Mid-sentence: fall back to the last word boundary inside the heard span,
  // so a partial word is never attributed as spoken.
  var cut = limit;
  while (cut > 0 && !_space.hasMatch(text[cut])) {
    cut--;
  }
  if (cut <= 0) {
    // The very first word needs more audio than was played: nothing was heard
    // completely, so the model must treat the whole reply as unheard.
    return 0;
  }
  while (cut < text.length && _space.hasMatch(text[cut])) {
    cut++;
  }
  return cut;
}

final RegExp _sentenceEnd = RegExp(r'''[.!?…。！？]["'»)\]]*''');
final RegExp _cjkTerminator = RegExp(r'[。！？]');
final RegExp _space = RegExp(r'\s');
