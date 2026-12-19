// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:fa/services/asr_service.dart';
import 'package:fa/services/web_media/microphone_recorder.dart';

/// Web microphones are available when `mediaDevices` and `MediaRecorder`
/// exist. In insecure contexts browsers omit the former.
bool get asrPlatformSupported => true;

/// Creates the MediaRecorder-backed [AsrApi]. [recorder] is injectable so
/// lifecycle tests never need a browser device or permission prompt.
AsrApi createAsrService({MicrophoneRecorder? recorder}) =>
    BrowserAsrApi(recorder: recorder);

/// Adapts browser Blob recordings to the existing path-based [AsrApi].
/// Bytes stay in this service's memory only; no object URL, persistent
/// storage, model change, or message send is involved.
final class BrowserAsrApi implements AsrApi {
  BrowserAsrApi({MicrophoneRecorder? recorder})
    : _recorder = recorder ?? createMicrophoneRecorder();

  final MicrophoneRecorder _recorder;
  final Map<String, Uint8List> _recordings = {};
  MicrophoneRecording? _active;
  final Stopwatch _elapsed = Stopwatch();

  @override
  Future<bool> get isAvailable async => _recorder.isSupported;

  @override
  Future<bool> requestAccess() async {
    if (!_recorder.isSupported) return false;
    try {
      // getUserMedia lives in start(): permission and capture are one browser
      // operation. Keeping the resulting session makes the following
      // startRecording() a no-op instead of prompting/requesting twice.
      await _startIfNeeded();
      return true;
    } on MicrophoneException {
      return false;
    }
  }

  @override
  Future<void> startRecording() async {
    if (!_recorder.isSupported) {
      throw StateError(
        'Microphone recording is not supported in this browser.',
      );
    }
    await _startIfNeeded();
  }

  Future<void> _startIfNeeded() async {
    if (_active != null) return;
    _recordings.clear();
    _active = await _recorder.start();
    _elapsed
      ..reset()
      ..start();
  }

  @override
  Future<AsrRecording> stopRecording() async {
    final active = _active;
    if (active == null) throw StateError('No recording was in progress.');
    _active = null;
    _elapsed.stop();
    final audio = await active.stop();
    _recordings[audio.fileName] = audio.bytes;
    return (
      path: audio.fileName,
      durationMs: _elapsed.elapsedMilliseconds,
      sampleRate: 0, // MediaRecorder does not expose the device's sample rate.
    );
  }

  @override
  Future<Uint8List> readRecording(String path) async {
    final bytes = _recordings[path];
    if (bytes == null) throw StateError('Recording is no longer available.');
    return bytes;
  }
}
