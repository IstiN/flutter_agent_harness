// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'asr_service.dart';
import 'web_media/microphone_pcm.dart';
import 'web_media/microphone_recorder.dart';

/// Web microphones are available when `mediaDevices` and `MediaRecorder`
/// exist. In insecure contexts browsers omit the former.
bool get asrPlatformSupported => true;

/// Starts a PCM tap on a browser capture stream. Injectable for tests.
typedef BrowserPcmMonitorStarter =
    Future<MicrophonePcmMonitor?> Function(Object? stream);

/// Creates the MediaRecorder-backed [AsrApi]. [recorder] is injectable so
/// lifecycle tests never need a browser device or permission prompt.
AsrApi createAsrService({MicrophoneRecorder? recorder}) =>
    BrowserAsrApi(recorder: recorder);

/// Adapts browser Blob recordings to the existing path-based [AsrApi].
/// Bytes stay in this service's memory only; no object URL, persistent
/// storage, model change, or message send is involved.
///
/// Also exposes live PCM16 16 kHz and a normalized level, so Flutter Web
/// voice calls can stream to AIIN realtime STT and auto-stop after a pause
/// the same way native capture does.
final class BrowserAsrApi implements AsrApi, AsrLevelSource, AsrLivePcmSource {
  BrowserAsrApi({
    MicrophoneRecorder? recorder,
    BrowserPcmMonitorStarter? pcmMonitorStarter,
  }) : _recorder = recorder ?? createMicrophoneRecorder(),
       _pcmMonitorStarter = pcmMonitorStarter ?? startMicrophonePcmMonitor;

  final MicrophoneRecorder _recorder;
  final BrowserPcmMonitorStarter _pcmMonitorStarter;
  final Map<String, Uint8List> _recordings = {};
  MicrophoneRecording? _active;
  MicrophonePcmMonitor? _pcm;
  final Stopwatch _elapsed = Stopwatch();

  /// PCM captured after the monitor starts but before live STT attaches.
  /// The realtime socket connects only after recording starts, and the
  /// AudioWorklet keeps posting during that gap. Without this buffer those
  /// frames were dropped, which clipped the start of a take (worse when
  /// Continuity Camera makes capture start slowly).
  final List<Uint8List> _preTapPcm = [];
  int _preTapBytes = 0;
  bool _liveTapAttached = false;
  void Function(Uint8List pcm)? _preTapListener;

  /// About 8 s of PCM16 16 kHz mono.
  static const _preTapMaxBytes = 16000 * 2 * 8;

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
    await _startPcmMonitor();
  }

  Future<void> _startPcmMonitor() async {
    await _stopPcmMonitor();
    final active = _active;
    if (active is! MicrophoneCaptureStream) return;
    try {
      _pcm = await _pcmMonitorStarter(
        (active as MicrophoneCaptureStream).captureStream,
      );
    } on Object {
      _pcm = null;
    }
    final pcm = _pcm;
    if (pcm == null) return;
    _preTapPcm.clear();
    _preTapBytes = 0;
    _liveTapAttached = false;
    void onEarlyPcm(Uint8List chunk) {
      if (_liveTapAttached || chunk.isEmpty) return;
      _preTapPcm.add(chunk);
      _preTapBytes += chunk.length;
      while (_preTapBytes > _preTapMaxBytes && _preTapPcm.isNotEmpty) {
        _preTapBytes -= _preTapPcm.removeAt(0).length;
      }
    }

    _preTapListener = onEarlyPcm;
    pcm.addListener(onEarlyPcm);
  }

  Future<void> _stopPcmMonitor() async {
    final pcm = _pcm;
    _pcm = null;
    final early = _preTapListener;
    _preTapListener = null;
    _preTapPcm.clear();
    _preTapBytes = 0;
    _liveTapAttached = false;
    if (pcm != null && early != null) {
      pcm.removeListener(early);
    }
    if (pcm == null) return;
    try {
      await pcm.stop();
    } on Object {
      // Best effort — the MediaRecorder take is independent.
    }
  }

  @override
  Future<double?> recordingLevel() async {
    if (_active == null) return null;
    return _pcm?.level;
  }

  @override
  Future<AsrLivePcmTap?> startLivePcm(
    void Function(Uint8List pcm) onPcm,
  ) async {
    final pcm = _pcm;
    if (_active == null || pcm == null) return null;
    _liveTapAttached = true;
    final early = _preTapListener;
    if (early != null) {
      pcm.removeListener(early);
      _preTapListener = null;
    }
    final buffered = List<Uint8List>.of(_preTapPcm);
    _preTapPcm.clear();
    _preTapBytes = 0;
    pcm.addListener(onPcm);
    for (final chunk in buffered) {
      onPcm(chunk);
    }
    return _BrowserLivePcmTap(pcm, onPcm);
  }

  @override
  Future<AsrRecording> stopRecording() async {
    final active = _active;
    if (active == null) throw StateError('No recording was in progress.');
    _active = null;
    _elapsed.stop();
    // Stop the PCM tap before releasing MediaStream tracks so the last
    // audio buffers already delivered stay available to live STT listeners.
    await _stopPcmMonitor();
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

final class _BrowserLivePcmTap implements AsrLivePcmTap {
  _BrowserLivePcmTap(this._monitor, this._onPcm);

  final MicrophonePcmMonitor _monitor;
  final void Function(Uint8List pcm) _onPcm;
  bool _closed = false;

  @override
  Future<void> finish() async {
    if (_closed) return;
    _closed = true;
    _monitor.removeListener(_onPcm);
  }

  @override
  Future<void> cancel() async {
    if (_closed) return;
    _closed = true;
    _monitor.removeListener(_onPcm);
  }
}
