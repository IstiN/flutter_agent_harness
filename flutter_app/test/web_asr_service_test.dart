import 'dart:typed_data';

import 'package:fa/services/asr_service_web.dart';
import 'package:fa/services/web_media/microphone_recorder.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeRecording implements MicrophoneRecording {
  _FakeRecording(this.bytes);

  final Uint8List bytes;
  var stopCalls = 0;
  var cancelCalls = 0;

  @override
  Future<MicrophoneException?> get done => Future.value();

  @override
  Future<MicrophoneAudio> stop() async {
    stopCalls++;
    return MicrophoneAudio(
      bytes: bytes,
      mimeType: 'audio/webm;codecs=opus',
      fileName: 'microphone-test.webm',
    );
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
  }
}

final class _FakeRecorder implements MicrophoneRecorder {
  _FakeRecorder(this.recording, {this.error});

  final _FakeRecording recording;
  final MicrophoneException? error;
  var startCalls = 0;

  @override
  bool get isSupported => true;

  @override
  Future<MicrophoneRecording> start() async {
    startCalls++;
    if (error != null) throw error!;
    return recording;
  }
}

void main() {
  test(
    'web AsrApi preserves webm bytes/name and starts one browser session',
    () async {
      final bytes = Uint8List.fromList(const [0, 1, 2, 255]);
      final recording = _FakeRecording(bytes);
      final recorder = _FakeRecorder(recording);
      final asr = BrowserAsrApi(recorder: recorder);

      expect(await asr.isAvailable, isTrue);
      expect(await asr.requestAccess(), isTrue);
      await asr.startRecording();
      expect(recorder.startCalls, 1);
      final take = await asr.stopRecording();

      expect(take.path, 'microphone-test.webm');
      expect(take.sampleRate, 0);
      expect(await asr.readRecording(take.path), same(bytes));
      expect(recording.stopCalls, 1);
      expect(recording.cancelCalls, 0);
    },
  );

  test('permission failure returns false without an active take', () async {
    final recorder = _FakeRecorder(
      _FakeRecording(Uint8List(0)),
      error: const MicrophoneException(MicrophoneErrorKind.permissionDenied),
    );
    final asr = BrowserAsrApi(recorder: recorder);
    expect(await asr.requestAccess(), isFalse);
    expect(recorder.startCalls, 1);
    await expectLater(asr.stopRecording(), throwsStateError);
  });

  test('MediaRecorder MIME mapping strips codecs and keeps extensions', () {
    expect(microphoneExtensionForMime('audio/webm;codecs=opus'), 'webm');
    expect(microphoneExtensionForMime('audio/ogg;codecs=opus'), 'ogg');
    expect(microphoneExtensionForMime('audio/mp4'), 'm4a');
    expect(microphoneExtensionForMime('audio/mpeg'), 'mp3');
    expect(microphoneExtensionForMime('audio/wav'), 'wav');
    expect(microphoneExtensionForMime(''), 'webm');
  });
}
