/// Energy + zero-crossing-rate voice activity detector.
library;

import 'dart:math' as math;
import 'dart:typed_data';

/// Tunables for [VoiceActivityDetector].
final class VoiceActivityConfig {
  /// Creates a VAD configuration.
  const VoiceActivityConfig({
    this.minRms = 0.02,
    this.maxZcr = 0.45,
    this.minSpeechDuration = const Duration(milliseconds: 200),
    this.releaseDuration = const Duration(milliseconds: 120),
  });

  /// Minimum normalized RMS energy to consider a frame voiced.
  final double minRms;

  /// Maximum zero-crossing ratio (rejects high-frequency noise/clicks).
  final double maxZcr;

  /// Continuous voiced time required before speech is confirmed (150-250 ms
  /// in the card defaults prevents knocks/coughs from triggering barge-in).
  final Duration minSpeechDuration;

  /// Continuous unvoiced time required before speech ends.
  final Duration releaseDuration;
}

/// Energy and zero-crossing statistics for one PCM16 frame.
final class VoiceActivityMetrics {
  /// Creates metrics for a frame.
  const VoiceActivityMetrics({required this.rms, required this.zcr});

  /// Normalized RMS energy in the range 0..1.
  final double rms;

  /// Zero-crossing ratio in the range 0..1.
  final double zcr;
}

/// Computes [VoiceActivityMetrics] over little-endian PCM16 [pcm16].
VoiceActivityMetrics computeVoiceActivityMetrics(Uint8List pcm16) {
  final samples = pcm16.length ~/ 2;
  if (samples == 0) {
    return const VoiceActivityMetrics(rms: 0, zcr: 0);
  }
  final data = ByteData.sublistView(pcm16);
  var sumSquares = 0.0;
  var crossings = 0;
  int? previous;
  for (var i = 0; i < samples; i++) {
    final sample = data.getInt16(i * 2, Endian.little);
    final normalized = sample / 32768.0;
    sumSquares += normalized * normalized;
    if (previous != null &&
        ((previous < 0 && sample >= 0) || (previous >= 0 && sample < 0))) {
      crossings++;
    }
    previous = sample;
  }
  final rms = math.sqrt(sumSquares / samples);
  final zcr = samples > 1 ? crossings / (samples - 1) : 0.0;
  return VoiceActivityMetrics(rms: rms, zcr: zcr);
}

/// Result of feeding one frame to [VoiceActivityDetector].
final class VoiceActivityUpdate {
  /// Creates an update.
  const VoiceActivityUpdate({
    required this.speechActive,
    required this.speechStarted,
    required this.speechEnded,
    required this.voiced,
    required this.metrics,
  });

  /// Whether the detector currently considers speech active.
  final bool speechActive;

  /// True on the frame that confirmed speech after the minimum duration.
  final bool speechStarted;

  /// True on the frame that ended speech after the release duration.
  final bool speechEnded;

  /// Whether the current frame itself passed the voiced-frame gate.
  final bool voiced;

  /// Frame metrics (useful for UI meters and tests).
  final VoiceActivityMetrics metrics;
}

/// Deterministic, timestamp-driven VAD.
///
/// The detector is a pure state machine: callers supply the frame timestamp,
/// so tests need no wall clock or timers.
final class VoiceActivityDetector {
  /// Creates a VAD with [config].
  VoiceActivityDetector({this.config = const VoiceActivityConfig()});

  /// Detector tuning.
  final VoiceActivityConfig config;

  bool _active = false;
  Duration? _candidateStart;
  Duration? _silenceStart;

  /// Whether speech is currently active.
  bool get speechActive => _active;

  /// Clears all detector state.
  void reset() {
    _active = false;
    _candidateStart = null;
    _silenceStart = null;
  }

  /// Feeds one PCM16 frame at [timestamp].
  VoiceActivityUpdate feed(Uint8List pcm16, {required Duration timestamp}) {
    final metrics = computeVoiceActivityMetrics(pcm16);
    final voiced =
        pcm16.isNotEmpty &&
        metrics.rms >= config.minRms &&
        metrics.zcr <= config.maxZcr;
    var started = false;
    var ended = false;
    if (voiced) {
      _silenceStart = null;
      if (!_active) {
        final candidate = _candidateStart ??= timestamp;
        if (timestamp - candidate >= config.minSpeechDuration) {
          _active = true;
          started = true;
        }
      }
    } else {
      _candidateStart = null;
      if (_active) {
        final silence = _silenceStart ??= timestamp;
        if (timestamp - silence >= config.releaseDuration) {
          _active = false;
          ended = true;
        }
      }
    }
    return VoiceActivityUpdate(
      speechActive: _active,
      speechStarted: started,
      speechEnded: ended,
      voiced: voiced,
      metrics: metrics,
    );
  }
}
