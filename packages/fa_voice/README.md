# fa_voice

Pure-Dart voice2voice primitives for the Flutter Agent Harness (issue #2813):

- PCM16 mono 16 kHz framing, ring buffer and WAV encoding;
- energy + zero-crossing-rate voice activity detection with min-speech guard;
- smart end-of-turn detection (base silence + incomplete-phrase extension);
- barge-in turn state machine (`idle → listening → thinking → speaking`);
- sentence chunking for streamed TTS;
- transport-neutral `VoiceLiveSession` over injected audio source/sink and
  STT/TTS/chat contracts.

No `dart:io`, no Flutter, no network — hosts provide platform audio edges and
provider adapters (`fa_llm` ships the OpenRouter STT/TTS wire).

```dart
final session = VoiceLiveSession(
  sink: audioSink,
  stt: sttClient,
  tts: ttsClient,
  chat: chatBridge,
);
await session.start();
```

Run the package tests (`dart test`) and the CRAP gate from this directory.
