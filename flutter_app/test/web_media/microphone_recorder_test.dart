import 'package:fa/services/web_media/microphone_recorder.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'native stub is unsupported and fails without requesting media',
    () async {
      final recorder = createMicrophoneRecorder();
      expect(recorder.isSupported, isFalse);
      await expectLater(
        recorder.start(),
        throwsA(
          isA<MicrophoneException>().having(
            (e) => e.kind,
            'kind',
            MicrophoneErrorKind.unsupported,
          ),
        ),
      );
    },
    skip: kIsWeb,
  );

  test('recorded audio keeps its actual bytes, MIME and file name', () {
    final bytes = Uint8List.fromList(const [0, 1, 2, 255]);
    final audio = MicrophoneAudio(
      bytes: bytes,
      mimeType: 'audio/webm;codecs=opus',
      fileName: 'microphone.webm',
    );
    expect(audio.bytes, same(bytes));
    expect(audio.mimeType, 'audio/webm;codecs=opus');
    expect(audio.fileName, 'microphone.webm');
    expect(microphoneExtensionForMime(audio.mimeType), 'webm');
  });

  test('MIME to extension mapping covers browser recorder formats', () {
    expect(microphoneExtensionForMime('audio/webm;codecs=opus'), 'webm');
    expect(microphoneExtensionForMime('audio/ogg;codecs=opus'), 'ogg');
    expect(microphoneExtensionForMime('audio/mp4'), 'm4a');
    expect(microphoneExtensionForMime('audio/mpeg'), 'mp3');
    expect(microphoneExtensionForMime('audio/wav'), 'wav');
    expect(microphoneExtensionForMime(''), 'webm');
  });
}
