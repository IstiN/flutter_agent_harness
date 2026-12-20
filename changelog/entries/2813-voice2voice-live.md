---
type: feature
scope: voice
issue: 2813
---

- feat(voice): voice2voice live mode over the active chat agent — new pure-Dart
  `fa_voice` package (VAD, smart end-of-turn, barge-in, sentence chunker,
  transport-neutral live session), OpenRouter STT/streaming-TTS adapters in
  `fa_llm`/`lib/src/voice`, `voice` model role + reused ASR/TTS media slots,
  thinking-level selection in the Flutter model picker, `/voice` live mode in
  the CLI, and a Gemini-Live-style overlay pinned over the active chat session
  in the Flutter app (steers transcripts into the ONE active agent; TTS
  streams back with barge-in).
