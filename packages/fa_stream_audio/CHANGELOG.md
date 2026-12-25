# Changelog

## 0.1.0

- Streaming PCM player (`fah/stream_audio`): `start`, `push`, `drain`,
  `stop`, `setSpeed`; host native implementations keep one audio graph per
  utterance (no per-chunk file player restarts).
