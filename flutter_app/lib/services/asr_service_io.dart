// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';

import 'package:fa/services/asr_service.dart';

/// Whether the current platform has a native microphone backend: the
/// `fah/mic` channel is wired up on macOS/iOS/Android/Windows (see
/// `MainFlutterWindow.swift`, `AppDelegate.swift`, `MicChannel.kt`,
/// `voice_audio_channels.cpp`).
bool get asrPlatformSupported =>
    Platform.isMacOS ||
    Platform.isIOS ||
    Platform.isAndroid ||
    Platform.isWindows;

/// Creates the method-channel-backed [AsrApi] (IO platforms).
AsrApi createAsrService() => const MethodChannelAsrApi();

/// [AsrApi] over the `fah/mic` method channel.
final class MethodChannelAsrApi
    implements AsrApi, AsrLevelSource, AsrLivePcmSource {
  const MethodChannelAsrApi();

  static const _channel = MethodChannel('fah/mic');

  @override
  Future<bool> get isAvailable async => asrPlatformSupported;

  @override
  Future<bool> requestAccess() async {
    if (!asrPlatformSupported) return false;
    try {
      final granted = await _channel.invokeMethod<bool>('requestAccess');
      return granted ?? false;
    } on MissingPluginException {
      // No native handler (e.g. unit tests) — treat as denied.
      return false;
    }
  }

  @override
  Future<void> startRecording() async {
    _ensureSupported();
    try {
      await _channel.invokeMethod<void>('startRecording');
    } on MissingPluginException {
      throw _unsupported();
    }
  }

  @override
  Future<AsrRecording> stopRecording() async {
    _ensureSupported();
    final Map<dynamic, dynamic>? raw;
    try {
      raw = await _channel.invokeMapMethod<dynamic, dynamic>('stopRecording');
    } on MissingPluginException {
      throw _unsupported();
    }
    if (raw == null) throw StateError('No recording was in progress.');
    return (
      path: raw['path']?.toString() ?? '',
      durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
      sampleRate: (raw['sampleRate'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  Future<double?> recordingLevel() async {
    if (!asrPlatformSupported) return null;
    try {
      return await _channel.invokeMethod<double>('recordingLevel');
    } on MissingPluginException {
      return null;
    } on PlatformException catch (error) {
      debugPrint('[voice] recordingLevel failed: $error');
      return null;
    }
  }

  @override
  Future<AsrLivePcmTap?> startLivePcm(
    void Function(Uint8List pcm) onPcm,
  ) async {
    if (!asrPlatformSupported) return null;
    String? path;
    try {
      path = await _channel.invokeMethod<String>('recordingPath');
    } on MissingPluginException {
      return null;
    } on PlatformException catch (error) {
      debugPrint('[voice] recordingPath failed: $error');
      return null;
    }
    if (path == null || path.isEmpty) return null;
    return _FilePcmTap.start(path, onPcm);
  }

  @override
  Future<Uint8List> readRecording(String path) => File(path).readAsBytes();

  static void _ensureSupported() {
    if (!asrPlatformSupported) throw _unsupported();
  }

  static StateError _unsupported() =>
      StateError('Microphone recording is not supported on this platform.');
}

/// Tails the native recorder's WAV file while it is being written and emits
/// PCM16 bytes after the `data` chunk header. Polling the file is the
/// portable way to reuse AVAudioRecorder's existing 16 kHz mono capture
/// without replacing the native engine.
final class _FilePcmTap implements AsrLivePcmTap {
  _FilePcmTap._(this._path, this._file, this._onPcm);

  final String _path;
  final RandomAccessFile _file;
  final void Function(Uint8List pcm) _onPcm;
  Timer? _timer;
  final List<int> _header = <int>[];
  final List<int> _odd = <int>[];
  var _dataStarted = false;
  var _busy = false;
  var _closed = false;
  var _bytesEmitted = 0;
  var _polls = 0;

  static Future<AsrLivePcmTap?> start(
    String path,
    void Function(Uint8List pcm) onPcm,
  ) async {
    RandomAccessFile? file;
    for (var attempt = 0; attempt < 10; attempt++) {
      try {
        file = await File(path).open();
        break;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
    }
    if (file == null) {
      debugPrint('[voice] AIN STT live pcm tap unavailable path=$path');
      return null;
    }
    final tap = _FilePcmTap._(path, file, onPcm);
    debugPrint('[voice] AIN STT live pcm tap start path=$path');
    await tap._poll();
    // 20 ms poll: with the 32 ms wire chunks this streams to the STT
    // socket at audio cadence instead of bursting once per 80 ms.
    tap._timer = Timer.periodic(
      const Duration(milliseconds: 20),
      (_) => unawaited(tap._poll()),
    );
    return tap;
  }

  Future<void> _poll() async {
    if (_busy || _closed) return;
    _busy = true;
    try {
      final length = await _file.length();
      final position = await _file.position();
      if (length > position) {
        final bytes = await _file.read(length - position);
        _polls++;
        _handle(bytes);
      }
    } on Object catch (error) {
      debugPrint('[voice] AIN STT live pcm read error $error');
    } finally {
      _busy = false;
    }
  }

  void _handle(List<int> bytes) {
    if (bytes.isEmpty) return;
    if (!_dataStarted) {
      _header.addAll(bytes);
      final idx = _findData(_header);
      if (idx < 0) {
        if (_header.length > 4096) {
          _header.removeRange(0, _header.length - 64);
        }
        return;
      }
      _dataStarted = true;
      final rest = _header.sublist(idx + 8);
      _header.clear();
      _emit(rest);
      return;
    }
    _emit(bytes);
  }

  void _emit(List<int> bytes) {
    if (bytes.isEmpty) return;
    if (_odd.isNotEmpty) {
      _odd.add(bytes.first);
      bytes = bytes.sublist(1);
    }
    if (bytes.length.isOdd) {
      _odd.add(bytes.last);
      bytes = bytes.sublist(0, bytes.length - 1);
    }
    final out = _odd.isEmpty ? bytes : <int>[..._odd, ...bytes];
    _odd.clear();
    if (out.isEmpty) return;
    _bytesEmitted += out.length;
    _onPcm(Uint8List.fromList(out));
  }

  static int _findData(List<int> bytes) {
    for (var i = 0; i + 8 <= bytes.length; i++) {
      if (bytes[i] == 0x64 &&
          bytes[i + 1] == 0x61 &&
          bytes[i + 2] == 0x74 &&
          bytes[i + 3] == 0x61) {
        return i;
      }
    }
    return -1;
  }

  @override
  Future<void> finish() async {
    if (_closed) return;
    _timer?.cancel();
    _timer = null;
    await _poll();
    if (_odd.isNotEmpty) {
      final out = Uint8List.fromList(_odd);
      _odd.clear();
      _bytesEmitted += out.length;
      _onPcm(out);
    }
    _closed = true;
    try {
      await _file.close();
    } on Object {
      // Best effort.
    }
    debugPrint(
      '[voice] AIN STT live pcm tap finish path=$_path '
      'polls=$_polls bytes=$_bytesEmitted',
    );
  }

  @override
  Future<void> cancel() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    _timer = null;
    try {
      await _file.close();
    } on Object {
      // Best effort.
    }
    debugPrint(
      '[voice] AIN STT live pcm tap cancel path=$_path bytes=$_bytesEmitted',
    );
  }
}
