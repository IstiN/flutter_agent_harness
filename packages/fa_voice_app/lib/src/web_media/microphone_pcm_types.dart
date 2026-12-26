import 'dart:typed_data';

/// Tails the browser microphone as PCM16 16 kHz mono while MediaRecorder
/// keeps the compressed take used by the post-stop fallback.
abstract interface class MicrophonePcmMonitor {
  /// Latest normalized level (0..1), or null before the first audio buffer.
  double? get level;

  void addListener(void Function(Uint8List pcm) onPcm);

  void removeListener(void Function(Uint8List pcm) onPcm);

  Future<void> stop();
}
