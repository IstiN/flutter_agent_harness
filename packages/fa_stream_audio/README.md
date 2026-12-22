# fa_stream_audio

Streaming PCM playback for live voice.

`PcmStreamPlayer` sends PCM16 mono frames to the host's `fah/stream_audio`
method channel; the host keeps **one** native audio graph for the call:

- macOS / iOS — `AVAudioEngine` + `AVAudioPlayerNode` + `AVAudioUnitVarispeed`;
- Android — `AudioTrack` in `MODE_STREAM`.

Frames are queued (`push`) and played back-to-back without a `play/stop` per
chunk. `drain()` resolves when all queued frames have played; `setSpeed`
updates the playback rate live (0.5–2.0×).
