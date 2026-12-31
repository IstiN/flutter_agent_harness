# Silero VAD model

`silero_vad.onnx` is the Silero VAD v5 ONNX model (16 kHz, 512-sample
windows plus 64-sample context/recurrent state), copied from the Pipecat
reference tree (`pipecat/src/pipecat/audio/vad/data/silero_vad.onnx`).
Used by the live voice barge-in detector through `onnxruntime`.
See the Silero VAD project for its license and attribution:
https://github.com/snakers4/silero-vad

# Smart Turn model (optional)

`smart_turn_v3.onnx` is the Smart Turn v3.2 endpointing model
(pipecat-ai/smart-turn-v3, `smart-turn-v3.2-cpu.onnx`). `SmartTurnScorer`
(`packages/fa_voice_app/lib/src/voice_smart_turn_io.dart`) loads it from the
asset path `assets/models/smart_turn_v3.onnx` and feeds it Whisper-style
log-mel features of the last 8 s of 16 kHz audio.

The asset is **optional**: when it is absent (or the ONNX runtime fails) the
scorer reports "unavailable", the failure is logged once, and the live session
falls back to the silence heuristic — a call never fails because of the model
(goal #2897, edge case E1).

Source: `https://huggingface.co/pipecat-ai/smart-turn-v3/resolve/main/smart-turn-v3.2-cpu.onnx`
(BSD-2-Clause, 8.7 MB, 16 kHz mono, 8 s window), shipped as
`smart_turn_v3.onnx` and registered in `flutter_app/pubspec.yaml`.
