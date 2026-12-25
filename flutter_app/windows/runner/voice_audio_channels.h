#ifndef RUNNER_VOICE_AUDIO_CHANNELS_H_
#define RUNNER_VOICE_AUDIO_CHANNELS_H_

#include <flutter/flutter_engine.h>

// Registers the `fah/mic` capture channel and the `fah/stream_audio`
// streaming PCM playback channel for the live voice path on Windows.
void RegisterVoiceAudioChannels(flutter::FlutterEngine* engine);

// Stops the native capture/playback threads before the engine shuts down.
void ShutdownVoiceAudioChannels();

#endif  // RUNNER_VOICE_AUDIO_CHANNELS_H_
