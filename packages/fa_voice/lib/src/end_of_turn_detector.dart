/// Silent-pause, incomplete-phrase and smart-turn end-of-turn detection.
library;

import 'dart:typed_data';

import 'turn_end_scorer.dart';

/// Tunables for the heuristic (silence + partial-text) endpointing path.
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

/// Tunables for the smart-turn (scorer-driven) endpointing path.
///
/// With a scorer the pause is judged by the model instead of a fixed silence:
/// a `complete` score commits the turn as soon as the pause reaches
/// [EndOfTurnConfig.baseSilence] (600 ms instead of the 1400 ms heuristic),
/// an `incomplete` score waits [incompleteDelay] longer and gates agent
/// output up to [maxWait].
final class SmartTurnConfig {
  /// Creates a smart-turn configuration.
  const SmartTurnConfig({
    this.smartTurnEnabled = true,
    this.smartTurnThreshold = 0.5,
    this.speculativeReopen = const Duration(milliseconds: 800),
    this.incompleteDelay = const Duration(milliseconds: 600),
    this.maxWait = const Duration(milliseconds: 2000),
    this.logger,
  });

  /// Whether a [TurnEndScorer] is consulted at all.
  ///
  /// `false` — or no scorer at all — reproduces the heuristic timeline
  /// byte-for-byte (the REG guard).
  final bool smartTurnEnabled;

  /// Minimum scorer probability treated as a complete turn.
  final double smartTurnThreshold;

  /// Window after a speculative soft-end during which resumed speech reopens
  /// the same turn instead of starting a new one (card knob
  /// `speculativeReopenMs`, 800 ms).
  final Duration speculativeReopen;

  /// Extra wait before committing when the scorer called the turn incomplete
  /// (card knob `incompleteDelay`, 600 ms).
  final Duration incompleteDelay;

  /// Hard cap on the endpointing wait from the last speech frame; agent output
  /// is gated no longer than this (card knob `maxWait`, 2 s).
  final Duration maxWait;

  /// Optional diagnostics sink; used to report a scorer failure exactly once.
  final void Function(String message)? logger;
}

/// Endpointing decision for one point in time.
enum TurnEndDecision {
  /// Keep listening: the pause is not long enough to judge the turn.
  none,

  /// The turn is over — commit the utterance now.
  complete,

  /// Committed on an unconfirmed (below threshold) score: the utterance may be
  /// sent to STT/LLM, but agent output is gated up to [SmartTurnConfig.maxWait].
  incomplete,
}

/// Audio window kept for the scorer: 16 s of 16 kHz mono PCM16.
const int smartTurnAudioWindowBytes = 16 * 16000 * 2;

/// Detects the end of a spoken turn from silence, partial text and — when a
/// [TurnEndScorer] is supplied — a smart-turn model score.
final class EndOfTurnDetector {
  /// Creates a detector with [config] and an optional [scorer].
  EndOfTurnDetector({
    this.config = const EndOfTurnConfig(),
    this.smart = const SmartTurnConfig(),
    TurnEndScorer? scorer,
  }) : _scorer = scorer;

  /// Heuristic tuning (silence windows and partial-text extension).
  final EndOfTurnConfig config;

  /// Smart-turn tuning (threshold, reopen window, delays).
  final SmartTurnConfig smart;

  final TurnEndScorer? _scorer;
  final List<int> _turnAudio = <int>[];
  Duration? _lastSpeechAt;
  String _partialTranscript = '';
  double? _turnEndProbability;
  Duration? _lastScorePause;
  bool _scoreInFlight = false;
  bool _scorerReady = false;
  bool _scorerUnavailable = false;
  bool _loggedScorerFailure = false;

  /// Latest partial transcript known by the controller (may be empty).
  String get partialTranscript => _partialTranscript;

  /// Latest smart-turn probability, or null when the current pause has not
  /// been scored yet.
  double? get turnEndProbability => _turnEndProbability;

  /// Timestamp of the last voiced frame since the last [reset] (null when the
  /// detector has not seen speech yet or the decision was reset).
  Duration? get lastSpeechAt => _lastSpeechAt;

  /// Whether the smart-turn path is live: a scorer is present, enabled and has
  /// not failed. When false the detector behaves exactly like the heuristic.
  bool get smartTurnActive =>
      smart.smartTurnEnabled && _scorer != null && !_scorerUnavailable;

  /// Resets timestamps, partial text, turn audio and scorer state.
  void reset() {
    _lastSpeechAt = null;
    _partialTranscript = '';
    _turnAudio.clear();
    _clearScore();
    _scorer?.reset();
  }

  /// Resets the current decision but keeps the turn audio and score, so a
  /// reopened turn is still scored on the whole utterance.
  void resetDecision() {
    _lastSpeechAt = null;
    _clearScore();
  }

  void _clearScore() {
    _turnEndProbability = null;
    _lastScorePause = null;
  }

  /// Records that voiced audio was observed at [timestamp].
  ///
  /// New speech invalidates the score of the previous pause, so the next
  /// pause is scored on the grown utterance.
  void noteSpeech(Duration timestamp) {
    if (timestamp != _lastSpeechAt) _clearScore();
    _lastSpeechAt = timestamp;
  }

  /// Appends turn audio (little-endian PCM16) for the next scorer pass.
  ///
  /// Only the last [smartTurnAudioWindowBytes] are kept.
  void noteAudio(Uint8List pcm16) {
    if (pcm16.isEmpty) return;
    _turnAudio.addAll(pcm16);
    final overflow = _turnAudio.length - smartTurnAudioWindowBytes;
    if (overflow > 0) _turnAudio.removeRange(0, overflow);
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

  /// Effective silence required by the heuristic at the current partial text.
  Duration get effectiveSilence => isIncompletePhrase(_partialTranscript)
      ? config.extendedSilence
      : config.baseSilence;

  /// Whether the pause at [now] calls for a fresh scorer pass.
  ///
  /// The first pass is requested as soon as the pause reaches
  /// [EndOfTurnConfig.baseSilence]; an unconfirmed turn is re-scored every
  /// [SmartTurnConfig.incompleteDelay] until [SmartTurnConfig.maxWait].
  bool scoreDue(Duration now) {
    if (!smartTurnActive || _scoreInFlight) return false;
    final last = _lastSpeechAt;
    if (last == null) return false;
    final pause = now - last;
    if (pause < config.baseSilence) return false;
    // Past the cap the decision is already made — another pass is pointless.
    if (pause >= smart.maxWait) return false;
    final previous = _lastScorePause;
    if (previous == null) return true;
    final probability = _turnEndProbability;
    if (probability == null) return false;
    if (probability >= smart.smartTurnThreshold) return false;
    return pause - previous >= smart.incompleteDelay;
  }

  /// Warms the scorer up (loads assets). Never throws: a failure marks the
  /// scorer unavailable and is logged once, so the heuristic takes over.
  Future<bool> warmUpScorer() async {
    final scorer = _scorer;
    if (!smartTurnActive || scorer == null) return false;
    try {
      await scorer.init();
      _scorerReady = true;
      return true;
    } on Object catch (error) {
      _markScorerUnavailable(error);
      return false;
    }
  }

  /// Scores the current turn audio at [now] and stores the probability.
  ///
  /// Returns the probability, or null when the scorer is unavailable, failed,
  /// or there is nothing to score. Never throws (edge case E1).
  Future<double?> scoreTurn(Duration now) async {
    final scorer = _scorer;
    final last = _lastSpeechAt;
    if (scorer == null || !smartTurnActive || last == null) return null;
    if (_scoreInFlight) return null;
    _scoreInFlight = true;
    final pause = now - last;
    try {
      if (!_scorerReady) {
        await scorer.init();
        _scorerReady = true;
      }
      final raw = await scorer.probability(Uint8List.fromList(_turnAudio));
      final probability = raw.isNaN ? 0.0 : raw.clamp(0.0, 1.0).toDouble();
      _turnEndProbability = probability;
      _lastScorePause = pause;
      return probability;
    } on Object catch (error) {
      _markScorerUnavailable(error);
      return null;
    } finally {
      _scoreInFlight = false;
    }
  }

  void _markScorerUnavailable(Object error) {
    _scorerUnavailable = true;
    _clearScore();
    if (_loggedScorerFailure) return;
    _loggedScorerFailure = true;
    smart.logger?.call(
      '[voice] smart-turn scorer unavailable, falling back to the silence '
      'heuristic: $error',
    );
  }

  /// Endpointing decision at [now].
  ///
  /// Without an active scorer this is the heuristic: [EndOfTurnConfig.baseSilence]
  /// or [EndOfTurnConfig.extendedSilence] when the partial looks unfinished.
  /// With a scorer the pause is judged by its probability (see
  /// [SmartTurnConfig]).
  TurnEndDecision decide(Duration now) {
    final last = _lastSpeechAt;
    if (last == null) return TurnEndDecision.none;
    if (!smartTurnActive) {
      return now - last >= effectiveSilence
          ? TurnEndDecision.complete
          : TurnEndDecision.none;
    }
    final pause = now - last;
    if (pause < config.baseSilence) return TurnEndDecision.none;
    final probability = _turnEndProbability;
    if (probability != null && probability >= smart.smartTurnThreshold) {
      return TurnEndDecision.complete;
    }
    if (pause >= smart.maxWait) return TurnEndDecision.incomplete;
    if (probability == null) return TurnEndDecision.none;
    if (pause >= config.baseSilence + smart.incompleteDelay) {
      return TurnEndDecision.incomplete;
    }
    return TurnEndDecision.none;
  }

  /// Whether the turn should end at [now] ([decide] != none).
  bool shouldEndTurn(Duration now) => decide(now) != TurnEndDecision.none;

  /// Whether agent output must be held at [now]: the turn was committed on an
  /// unconfirmed score and the confirmation has not arrived yet, capped by
  /// [SmartTurnConfig.maxWait] from the last speech frame.
  bool isOutputGated(Duration now) {
    if (!smartTurnActive) return false;
    final last = _lastSpeechAt;
    if (last == null) return false;
    final pause = now - last;
    if (pause < config.baseSilence) return false;
    if (pause >= smart.maxWait) return false;
    final probability = _turnEndProbability;
    return probability == null || probability < smart.smartTurnThreshold;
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
