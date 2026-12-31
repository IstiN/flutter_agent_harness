// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Audio-capture constraints for a voice call (card C6).
///
/// The platform edges map these onto their own API: the web recorder turns
/// them into `getUserMedia` `MediaTrackConstraints`, Android already records
/// with `VOICE_COMMUNICATION`, and the iOS/macOS capture runs the
/// voice-processing input node in the `.voiceChat` session mode. Keeping the
/// request in one pure-Dart value lets a host-agnostic test assert what the
/// capture path asks for, even though the browser call itself only compiles
/// for the web.
library;

/// The platform echo/noise processing a call capture asks for.
final class VoiceCaptureConstraints {
  /// Creates a capture constraint set.
  const VoiceCaptureConstraints({
    this.echoCancellation = true,
    this.noiseSuppression = true,
    this.autoGainControl = true,
    this.voiceIsolation = true,
  });

  /// Request the browser/OS acoustic echo canceller.
  final bool echoCancellation;

  /// Request noise suppression (fan, keyboard, street).
  final bool noiseSuppression;

  /// Request automatic gain control (speaker distance changes mid-call).
  final bool autoGainControl;

  /// Request the stricter voice-isolation processing where the browser has it.
  final bool voiceIsolation;

  /// Constraint names and values, as requested from the platform.
  Map<String, Object?> toJson() => {
    'echoCancellation': echoCancellation,
    'noiseSuppression': noiseSuppression,
    'autoGainControl': autoGainControl,
    'voiceIsolation': voiceIsolation,
  };
}

/// What a live voice call asks of the audio path: every platform processing
/// step the browser/OS can give us, so the microphone does not hear our own
/// TTS playback.
const VoiceCaptureConstraints voiceCallCaptureConstraints =
    VoiceCaptureConstraints();
