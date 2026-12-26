import 'microphone_recorder_types.dart';

class UnsupportedMicrophoneRecorder implements MicrophoneRecorder {
  const UnsupportedMicrophoneRecorder();

  @override
  bool get isSupported => false;

  @override
  Future<MicrophoneRecording> start() =>
      Future.error(const MicrophoneException(MicrophoneErrorKind.unsupported));
}

MicrophoneRecorder createMicrophoneRecorder() =>
    const UnsupportedMicrophoneRecorder();
