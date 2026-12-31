/// Software residual-echo gate for platforms without a platform AEC.
///
/// The platform path (Android `VOICE_COMMUNICATION`, iOS `.voiceChat`, web
/// `echoCancellation: true`) removes most of the echo in the audio graph. Where
/// that is unavailable — or where it leaves a residual — the microphone still
/// hears our own TTS playback and the VAD trips on it, which opens a false
/// barge-in.
///
/// [EchoGate] compares every microphone frame against the reference playback
/// samples (normalized cross-correlation with a short lag search) and tells the
/// caller to drop a frame that is dominated by that reference. It is enabled
/// only while assistant playback is active: with no reference audio it passes
/// everything. Real user speech during playback (double-talk) stays
/// uncorrelated enough to pass, and an inconclusive correlation always passes —
/// a missed suppression costs one noisy frame, a wrong suppression costs the
/// user's sentence.
///
/// Pure Dart and clock-free: hosts feed the playback reference and the mic
/// frames they already have.
library;

import 'dart:math' as math;
import 'dart:typed_data';

/// Tunables for [EchoGate].
final class EchoGateConfig {
  /// Creates a gate configuration.
  const EchoGateConfig({
    this.correlationThreshold = 0.65,
    this.maxLagMs = 60,
    this.windowMs = 60,
    this.minMicRms = 0.004,
    this.minReferenceRms = 0.004,
  });

  /// Normalized cross-correlation at or above which a frame counts as our own
  /// playback. Higher = more conservative (more double-talk passes).
  final double correlationThreshold;

  /// Longest playback-to-microphone delay searched (ms).
  final int maxLagMs;

  /// How much recent playback the gate keeps as the correlation reference (ms).
  ///
  /// The retained reference is `windowMs + maxLagMs` long so a full frame can
  /// be correlated at every lag up to [maxLagMs].
  final int windowMs;

  /// Frames quieter than this are never treated as echo (nothing to suppress).
  final double minMicRms;

  /// Reference audio quieter than this never suppresses anything.
  final double minReferenceRms;
}

/// Drops microphone frames that are dominated by the assistant's own playback.
final class EchoGate {
  /// Creates a gate for 16 kHz mono PCM16 frames.
  EchoGate({this.config = const EchoGateConfig(), this.sampleRate = 16000})
    : _windowSamples =
          ((config.windowMs + config.maxLagMs) * sampleRate / 1000).round();

  /// Gate tuning.
  final EchoGateConfig config;

  /// PCM sample rate of both edges (Hz).
  final int sampleRate;

  final int _windowSamples;
  final List<double> _reference = <double>[];
  double _lastCorrelation = 0;
  int _suppressed = 0;
  int _examined = 0;

  /// Correlation of the most recently examined frame (0 when none).
  double get lastCorrelation => _lastCorrelation;

  /// Frames suppressed since the last [reset].
  int get suppressedFrames => _suppressed;

  /// Frames examined since the last [reset].
  int get examinedFrames => _examined;

  /// Whether a reference (our own playback) is currently being held.
  bool get hasReference => _reference.length >= 64;

  /// Appends the PCM16 [pcm16] currently going to the speaker.
  ///
  /// Called from the playback path only: while nothing plays, the gate has no
  /// reference and passes every frame.
  void noteReference(Uint8List pcm16) {
    if (pcm16.length < 2) return;
    final samples = _toFloat(pcm16);
    _reference.addAll(samples);
    final overflow = _reference.length - _windowSamples;
    if (overflow > 0) _reference.removeRange(0, overflow);
  }

  /// Whether [micFrame] is dominated by our own playback and must not reach
  /// VAD/STT.
  ///
  /// Returns false — the frame passes — when there is no reference, when the
  /// frame is quiet, or when the correlation stays below the threshold.
  bool suppresses(Uint8List micFrame) {
    final mic = _toFloat(micFrame);
    if (mic.length < 32) return false;
    _examined++;
    final micRms = _rms(mic);
    if (micRms < config.minMicRms) {
      _lastCorrelation = 0;
      return false;
    }
    final reference = _reference;
    if (reference.length < mic.length) {
      _lastCorrelation = 0;
      return false;
    }
    final refRms = _rms(reference);
    if (refRms < config.minReferenceRms) {
      _lastCorrelation = 0;
      return false;
    }
    final maxLag = (config.maxLagMs * sampleRate / 1000).round();
    // The frame was captured after the reference was emitted: correlate the
    // microphone frame with every reference window inside the lag search.
    final lastStart = reference.length - mic.length;
    var best = 0.0;
    // Stride 2 samples (0.125 ms) keeps the search cheap at 32 ms frames.
    for (var lag = 0; lag <= maxLag; lag += 2) {
      final start = lastStart - lag;
      if (start < 0) break;
      final corr = _normalizedCorrelation(mic, micRms, reference, start);
      if (corr > best) best = corr;
      if (best >= 1.0) break;
    }
    _lastCorrelation = best;
    final echo = best >= config.correlationThreshold;
    if (echo) _suppressed++;
    return echo;
  }

  /// Normalized cross-correlation of [mic] with `reference[start..]`.
  double _normalizedCorrelation(
    List<double> mic,
    double micRms,
    List<double> reference,
    int start,
  ) {
    var dot = 0.0;
    var refEnergy = 0.0;
    for (var i = 0; i < mic.length; i++) {
      final r = reference[start + i];
      dot += mic[i] * r;
      refEnergy += r * r;
    }
    if (refEnergy <= 0) return 0;
    final refRms = math.sqrt(refEnergy / mic.length);
    final denom = mic.length * micRms * refRms;
    if (denom <= 0) return 0;
    return (dot / denom).abs();
  }

  /// Drops the retained reference (call when playback stops).
  void reset() {
    _reference.clear();
    _lastCorrelation = 0;
    _suppressed = 0;
    _examined = 0;
  }
}

List<double> _toFloat(Uint8List pcm16) {
  final samples = pcm16.length ~/ 2;
  final view = ByteData.sublistView(pcm16, 0, samples * 2);
  final out = List<double>.filled(samples, 0);
  for (var i = 0; i < samples; i++) {
    out[i] = view.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return out;
}

double _rms(List<double> samples) {
  if (samples.isEmpty) return 0;
  var sum = 0.0;
  for (final value in samples) {
    sum += value * value;
  }
  return math.sqrt(sum / samples.length);
}
