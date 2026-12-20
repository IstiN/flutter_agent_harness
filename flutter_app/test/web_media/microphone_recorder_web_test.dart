import 'package:fa/services/web_media/microphone_recorder.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'microphone_recorder_web_fixture_stub.dart'
    if (dart.library.html) 'microphone_recorder_web_fixture_web.dart'
    as fixture;

void main() {
  test(
    'browser adapter feature detection does not request microphone access',
    () {
      final recorder = createMicrophoneRecorder();
      // The conditional export compiles package:web here. No call to start()
      // means no permission prompt, device, or remote network is used.
      expect(recorder.isSupported, isA<bool>());
    },
    skip: !kIsWeb,
  );

  test(
    'MediaRecorder error releases tracks and completes terminal failure',
    () => fixture.runMediaRecorderErrorRegression(),
    skip: !kIsWeb,
  );
}
