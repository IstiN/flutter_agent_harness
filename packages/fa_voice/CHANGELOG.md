## 0.2.0

- Smart-turn endpointing seam (`TurnEndScorer`, `SmartTurnConfig`) and the
  phase machine (`VoiceTurnPhase`, reopen of the same turn).
- False-interruption resume: suspension buffer, word counting, rewind and
  fade-in helpers (`false_interruption.dart`).
- Turn latency accounting (`TurnLatencyTracker`, `TurnLatencyRecord`) and
  fixed/active progressive partials (`ProgressiveTranscript`).
- Played-audio truncation (`PlayedAudioTruncation`,
  `truncateAssistantToPlayed`) and the residual `EchoGate`.

## 0.1.0

- Initial release: PCM/WAV framing, VAD, smart end-of-turn, barge-in turn
  controller, sentence chunker and transport-neutral live voice session.
