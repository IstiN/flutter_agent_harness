/// Level-based pause detection for turn-based host audio edges.
///
/// Hosts whose microphone API exposes a periodic normalized level (for
/// example AVAudioRecorder metering) use this detector to auto-stop a take
/// after a real pause, without requiring raw PCM streaming.
library;

/// Detects the end of a spoken take from a periodic normalized audio level.
final class VoicePauseDetector {
  /// Creates a detector.
  VoicePauseDetector({
    this.speechThreshold = 0.25,
    this.minSpeech = const Duration(milliseconds: 150),
    this.silence = const Duration(milliseconds: 900),
  });

  /// Normalized level (0..1) at or above which the take is considered voiced.
  final double speechThreshold;

  /// Minimum accumulated voiced time before a pause may end the take.
  final Duration minSpeech;

  /// Continuous silence after speech that ends the take.
  final Duration silence;

  Duration _speech = Duration.zero;
  Duration _silence = Duration.zero;
  bool _heardSpeech = false;

  /// Whether any voiced sample has been observed since [reset].
  bool get heardSpeech => _heardSpeech;

  /// Accumulated voiced time since [reset].
  Duration get voicedDuration => _speech;

  /// Accumulated trailing silence since the last voiced sample.
  Duration get silenceDuration => _silence;

  /// Resets all accumulated state.
  void reset() {
    _speech = Duration.zero;
    _silence = Duration.zero;
    _heardSpeech = false;
  }

  /// Feeds one normalized [level] covering [elapsed].
  ///
  /// Returns true once the take has heard enough speech and then stayed
  /// silent for [silence].
  bool addSample(double level, Duration elapsed) {
    if (level >= speechThreshold) {
      _heardSpeech = true;
      _speech += elapsed;
      _silence = Duration.zero;
      return false;
    }
    if (!_heardSpeech) return false;
    _silence += elapsed;
    if (_speech < minSpeech) return false;
    return _silence >= silence;
  }
}
