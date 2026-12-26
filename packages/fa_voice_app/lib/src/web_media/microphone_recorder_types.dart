import 'dart:typed_data';

/// Browser failures that need different user feedback from a recorder error.
enum MicrophoneErrorKind { unsupported, permissionDenied, cancelled, failed }

class MicrophoneException implements Exception {
  const MicrophoneException(this.kind, [this.message = '']);

  final MicrophoneErrorKind kind;
  final String message;

  @override
  String toString() => message.isEmpty ? kind.name : '$kind: $message';
}

/// The container reported by MediaRecorder, not a guess from a file picker.
class MicrophoneAudio {
  const MicrophoneAudio({
    required this.bytes,
    required this.mimeType,
    required this.fileName,
  });

  final Uint8List bytes;
  final String mimeType;
  final String fileName;
}

/// Optional: a capture that can expose the live MediaStream for a PCM tap.
abstract interface class MicrophoneCaptureStream {
  /// Browser MediaStream, or null when the capture cannot be tapped.
  Object? get captureStream;
}

/// One active capture. Both terminal operations release all MediaStream tracks.
abstract interface class MicrophoneRecording {
  /// Terminal notification: null for an ordinary stop/cancel, or the recorder
  /// failure that ended capture asynchronously. It never completes as an error.
  Future<MicrophoneException?> get done;

  Future<MicrophoneAudio> stop();
  Future<void> cancel();
}

/// Injectable platform boundary: widget tests use a fake, native uses the stub,
/// and web uses MediaRecorder without a plugin or a real device in tests.
abstract interface class MicrophoneRecorder {
  bool get isSupported;
  Future<MicrophoneRecording> start();
}

String microphoneExtensionForMime(String mimeType) {
  final mime = mimeType.split(';').first.trim().toLowerCase();
  return switch (mime) {
    'audio/ogg' => 'ogg',
    'audio/mp4' || 'audio/x-m4a' => 'm4a',
    'audio/mpeg' => 'mp3',
    'audio/wav' || 'audio/x-wav' => 'wav',
    'audio/aac' => 'aac',
    'audio/flac' => 'flac',
    _ => 'webm',
  };
}
