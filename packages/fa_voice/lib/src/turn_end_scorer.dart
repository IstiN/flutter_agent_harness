/// Seam for a turn-end (smart-turn) scoring model.
///
/// The package stays pure Dart: the model itself (for example Smart Turn v3.2
/// over ONNX) lives in the host package next to the existing Silero VAD
/// adapter and implements this interface. When no scorer is supplied — or the
/// scorer fails to load — [EndOfTurnDetector] falls back to the silence +
/// partial-text heuristic, so a missing model asset degrades latency only.
///
/// The scorer sees the audio of the *current* turn as little-endian PCM16
/// (16 kHz mono, the same framing as the microphone edge) and answers with a
/// probability in `0..1` that the speaker has finished the turn.
library;

import 'dart:typed_data';

/// Scores whether the speaker finished the turn in the current audio buffer.
abstract interface class TurnEndScorer {
  /// Loads model assets and warms the runtime.
  ///
  /// Called lazily by [EndOfTurnDetector] before the first [probability]
  /// call. Throwing here is treated as "scorer unavailable": the detector logs
  /// once and falls back to the heuristic instead of failing the call.
  Future<void> init();

  /// Clears per-turn state (audio buffers, model cache) for a new turn.
  void reset();

  /// Probability in `0..1` that the utterance in [pcm16] is complete.
  ///
  /// [pcm16] is little-endian PCM16 (16 kHz mono) of the turn so far; its
  /// length is capped by the detector's audio window.
  Future<double> probability(Uint8List pcm16);
}
