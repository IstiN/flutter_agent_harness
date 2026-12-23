# Silero VAD model

`silero_vad.onnx` is the Silero VAD v5 ONNX model (16 kHz, 512-sample
windows plus 64-sample context/recurrent state), copied from the Pipecat
reference tree (`pipecat/src/pipecat/audio/vad/data/silero_vad.onnx`).
Used by the live voice barge-in detector through `onnxruntime`.
See the Silero VAD project for its license and attribution:
https://github.com/snakers4/silero-vad
