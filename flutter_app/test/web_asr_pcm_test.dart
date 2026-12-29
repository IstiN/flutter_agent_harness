import 'dart:io';
import 'dart:typed_data';

import 'package:fa/services/asr_service.dart';
import 'package:fa/services/asr_service_web.dart';
import 'package:fa/services/web_media/microphone_recorder.dart';
import 'package:fa_voice_app/src/web_media/microphone_pcm_convert.dart';
import 'package:fa_voice_app/src/web_media/microphone_pcm_types.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeRecording
    implements MicrophoneRecording, MicrophoneCaptureStream {
  _FakeRecording(this.bytes);

  final Uint8List bytes;

  @override
  Object? get captureStream => 'stream';

  @override
  Future<MicrophoneException?> get done => Future.value();

  @override
  Future<MicrophoneAudio> stop() async => MicrophoneAudio(
    bytes: bytes,
    mimeType: 'audio/webm;codecs=opus',
    fileName: 'microphone-test.webm',
  );

  @override
  Future<void> cancel() async {}
}

final class _FakeRecorder implements MicrophoneRecorder {
  _FakeRecorder(this.recording);
  final _FakeRecording recording;

  @override
  bool get isSupported => true;

  @override
  Future<MicrophoneRecording> start() async => recording;
}

final class _FakeMonitor implements MicrophonePcmMonitor {
  final List<void Function(Uint8List pcm)> listeners = [];
  double? _level;
  var stopped = false;

  @override
  double? get level => _level;

  void emit(Uint8List pcm, double level) {
    _level = level;
    for (final listener in List.of(listeners)) {
      listener(pcm);
    }
  }

  @override
  void addListener(void Function(Uint8List pcm) onPcm) => listeners.add(onPcm);

  @override
  void removeListener(void Function(Uint8List pcm) onPcm) =>
      listeners.remove(onPcm);

  @override
  Future<void> stop() async {
    stopped = true;
    listeners.clear();
  }
}

Uint8List _pcm16(List<int> samples) {
  final out = Uint8List(samples.length * 2);
  final view = ByteData.sublistView(out);
  for (var i = 0; i < samples.length; i++) {
    view.setInt16(i * 2, samples[i], Endian.little);
  }
  return out;
}

void main() {
  test('48 kHz float mic samples resample to PCM16 16 kHz', () {
    final input = Float32List(480);
    for (var i = 0; i < input.length; i++) {
      input[i] = 0.25;
    }
    final pcm = Pcm16kResampler(48000).convert(input);
    // 480 samples at 48 kHz are 10 ms, which is 160 samples at 16 kHz.
    expect(pcm.length ~/ 2, closeTo(160, 1));
    final view = ByteData.sublistView(pcm);
    expect(view.getInt16(0, Endian.little), closeTo(0.25 * 32767, 2));
  });

  test('pcm16 level matches native min(1, rms * 4)', () {
    expect(pcm16Level(_pcm16(List.filled(32, 0))), 0);
    final loud = pcm16Level(_pcm16(List.filled(32, 20000)));
    expect(loud, 1.0);
    final speech = pcm16Level(_pcm16(List.filled(32, 4000)));
    expect(speech, greaterThan(0.35));
    expect(speech, lessThan(1.0));
  });

  test('browser ASR exposes live PCM and level for pause detection', () async {
    final monitor = _FakeMonitor();
    final asr = BrowserAsrApi(
      recorder: _FakeRecorder(_FakeRecording(Uint8List.fromList([1, 2, 3]))),
      pcmMonitorStarter: (stream) async {
        expect(stream, 'stream');
        return monitor;
      },
    );

    expect(asr, isA<AsrLivePcmSource>());
    expect(asr, isA<AsrLevelSource>());

    await asr.startRecording();
    expect(await asr.recordingLevel(), isNull);

    final chunks = <Uint8List>[];
    final tap = await asr.startLivePcm(chunks.add);
    expect(tap, isNotNull);

    final pcm = _pcm16(List.filled(160, 5000));
    monitor.emit(pcm, 0.7);
    expect(chunks, hasLength(1));
    expect(chunks.single, pcm);
    expect(await asr.recordingLevel(), 0.7);

    await tap!.finish();
    monitor.emit(pcm, 0.2);
    expect(chunks, hasLength(1));

    final take = await asr.stopRecording();
    expect(take.path, 'microphone-test.webm');
    expect(monitor.stopped, isTrue);
    expect(await asr.recordingLevel(), isNull);
  });

  test('web mic capture prefers AudioWorklet so main-thread stalls cannot replay buffers', () {
    final source = File(
      '../packages/fa_voice_app/lib/src/web_media/microphone_pcm_web.dart',
    ).readAsStringSync();
    expect(source, contains('AudioWorkletNode'));
    expect(source, contains('fah-mic-capture'));
    expect(source, contains('audioWorklet.addModule'));
    // ScriptProcessor remains only as the fallback when the worklet cannot load.
    expect(source, contains('_startScriptProcessor'));
    expect(
      source.indexOf('_tryStartWorklet'),
      lessThan(source.indexOf('_startScriptProcessor(source, mute)')),
    );
  });
}
