/// CLI audio-edge contract for voice2voice sessions.
library;

import 'package:fa_voice/fa_voice.dart';

/// A host-provided microphone/player pair for a CLI live voice session.
final class VoiceCliAudioEdge {
  /// Creates an audio edge.
  const VoiceCliAudioEdge({required this.source, required this.sink});

  /// Microphone PCM stream.
  final VoiceAudioSource source;

  /// Speaker PCM sink.
  final VoiceAudioSink sink;
}

/// Lazily creates a CLI audio edge; null = no audio backend on this host.
typedef VoiceCliAudioEdgeFactory = Future<VoiceCliAudioEdge?> Function();
