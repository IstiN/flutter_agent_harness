/// Silent-pause and incomplete-phrase end-of-turn detection.
library;

/// Tunables for [EndOfTurnDetector].
final class EndOfTurnConfig {
  /// Creates a turn-detection configuration.
  const EndOfTurnConfig({
    this.baseSilence = const Duration(milliseconds: 600),
    this.extendedSilence = const Duration(milliseconds: 1400),
  });

  /// Pause after speech that completes a turn.
  final Duration baseSilence;

  /// Extended pause when the partial transcript looks unfinished.
  final Duration extendedSilence;
}

/// Detects the end of a spoken turn from silence plus optional partial text.
final class EndOfTurnDetector {
  /// Creates a detector with [config].
  EndOfTurnDetector({this.config = const EndOfTurnConfig()});

  /// Detector tuning.
  final EndOfTurnConfig config;

  Duration? _lastSpeechAt;
  String _partialTranscript = '';

  /// Latest partial transcript known by the controller (may be empty).
  String get partialTranscript => _partialTranscript;

  /// Resets timestamps and partial text.
  void reset() {
    _lastSpeechAt = null;
    _partialTranscript = '';
  }

  /// Records that voiced audio was observed at [timestamp].
  void noteSpeech(Duration timestamp) {
    _lastSpeechAt = timestamp;
  }

  /// Updates the partial transcript used for the semantic extension check.
  void updatePartialTranscript(String text) {
    _partialTranscript = text;
  }

  /// Whether [text] ends with an unfinished connector/preposition.
  ///
  /// Explicit sentence punctuation (`.`, `?`, `!`) always closes the phrase;
  /// commas, ellipses, dashes and a trailing connector extend the wait.
  bool isIncompletePhrase(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return false;
    if (trimmed.endsWith('...') || trimmed.endsWith('…')) return true;
    if (RegExp(r'[.!?。！？]$').hasMatch(trimmed)) return false;
    if (RegExp(r'[,;:…—-]$').hasMatch(trimmed)) return true;
    final last = trimmed
        .split(RegExp(r'\s+'))
        .last
        .toLowerCase()
        .replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
    if (last.isEmpty) return false;
    return _incompleteWords.contains(last);
  }

  /// Effective silence required at the current partial transcript.
  Duration get effectiveSilence => isIncompletePhrase(_partialTranscript)
      ? config.extendedSilence
      : config.baseSilence;

  /// Whether the turn should end at [now].
  bool shouldEndTurn(Duration now) {
    final last = _lastSpeechAt;
    if (last == null) return false;
    return now - last >= effectiveSilence;
  }
}

const Set<String> _incompleteWords = {
  'и',
  'а',
  'но',
  'или',
  'что',
  'чтобы',
  'как',
  'когда',
  'если',
  'в',
  'во',
  'на',
  'с',
  'со',
  'к',
  'ко',
  'по',
  'за',
  'под',
  'над',
  'из',
  'от',
  'до',
  'для',
  'о',
  'об',
  'при',
  'про',
  'через',
  'без',
  'у',
  'то',
  'это',
  'and',
  'or',
  'but',
  'so',
  'because',
  'if',
  'when',
  'while',
  'with',
  'without',
  'to',
  'for',
  'of',
  'in',
  'on',
  'at',
  'by',
  'from',
  'as',
  'that',
  'which',
  'the',
  'a',
  'an',
};
