---
type: feat
scope: voice
issue: 2897
---

- feat(voice): voice calls carry six reliability/latency pieces borrowed
  from `huggingface/speech-to-speech` (ideas only, no Python runtime):
  smart-turn endpointing + turn phases (C1), false-interruption resume
  (C2), per-turn latency accounting (C3), fixed/active progressive STT
  partials (C4), played-audio truncation of model history (C5) and an
  acoustic echo path (C6).
- feat(voice): `TurnEndScorer` seam + Smart Turn v3.2 ONNX scorer
  (`assets/models/smart_turn_v3.onnx`, Whisper log-mel features via
  `onnxruntime_v2`) with a web stub; `SmartTurnConfig` (`threshold 0.5`,
  `speculativeReopen 800 ms`, `incompleteDelay 600 ms`, `maxWait 2000 ms`)
  and a fallback to the existing 600/1400 ms heuristic (REG timeline
  unchanged without a scorer). `VoiceTurnPhase` + `VoiceTurnReopenedEvent`
  reopen the same turn when speech resumes inside the window.
- feat(voice): barge-in suspends instead of cancelling — the interrupting
  turn's transcript decides (`minInterruptionWords`, app default 2):
  fewer words resumes the reply (≤600 ms rewind + 10 ms fade-in, ring up
  to 10 min, `MAX_SUSPENDED_S 30 s`), otherwise the reply is dropped.
- feat(voice): `TurnLatencyTracker`/`TurnLatencyRecord` +
  `VoiceTurnLatencyEvent` + one `voice_latency …` line per turn; UI shows
  `ProgressiveTranscript` fixed+active text while the final prompt uses
  the STT final.
- feat(voice): on barge-in the last assistant history item is truncated to
  the audio actually played (`truncateAssistantToPlayed`), and the
  `[voice interruption]` decorator covers only the unheard remainder.
- feat(voice): web capture requests `echoCancellation/noiseSuppression/
  autoGainControl` (+`voiceIsolation`), iOS/macOS use the `.voiceChat`
  audio-session mode, and a residual `EchoGate` (normalised
  cross-correlation against the played reference) drops echo frames
  before VAD while passing double-talk.
