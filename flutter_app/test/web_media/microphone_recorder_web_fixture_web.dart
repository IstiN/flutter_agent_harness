import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:fa/services/web_media/microphone_recorder_types.dart';
import 'package:fa/services/web_media/microphone_recorder_web.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;

/// Drives the real browser adapter with JS objects only: no device, permission,
/// package:web constructor requirement, or network is involved.
Future<void> runMediaRecorderErrorRegression() async {
  var trackStopCalls = 0;
  var recorderStopCalls = 0;

  final track = JSObject();
  track['stop'] = (() => trackStopCalls++).toJS;
  final tracks = <JSObject>[track].toJS;
  final stream = JSObject();
  stream['getTracks'] = (() => tracks).toJS;

  final recorder = JSObject();
  recorder['state'] = 'recording'.toJS;
  recorder['mimeType'] = 'audio/webm'.toJS;
  recorder['start'] = (() {}).toJS;
  recorder['stop'] = (() {
    recorderStopCalls++;
    recorder['state'] = 'inactive'.toJS;
  }).toJS;

  final recording = BrowserMicrophoneRecording(
    stream as web.MediaStream,
    recorder as web.MediaRecorder,
    'audio/webm',
  );
  recording.start();

  // Match the browser's terminal error state, then invoke the exact handler
  // installed by BrowserMicrophoneRecording.
  recorder['state'] = 'inactive'.toJS;
  final onError = recorder['onerror'] as JSFunction;
  onError.callAsFunction(recorder, web.Event('error'));

  // This must happen synchronously in onerror, not in a later stop/cancel.
  expect(trackStopCalls, 1);
  final terminal = await recording.done;
  expect(
    terminal,
    isA<MicrophoneException>().having(
      (error) => error.kind,
      'kind',
      MicrophoneErrorKind.failed,
    ),
  );

  await expectLater(
    recording.stop(),
    throwsA(
      isA<MicrophoneException>().having(
        (error) => error.kind,
        'kind',
        MicrophoneErrorKind.failed,
      ),
    ),
  );
  await expectLater(recording.stop(), throwsA(isA<MicrophoneException>()));
  await recording.cancel();
  await recording.cancel();

  expect(recorderStopCalls, 0);
  expect(trackStopCalls, 1);
}
