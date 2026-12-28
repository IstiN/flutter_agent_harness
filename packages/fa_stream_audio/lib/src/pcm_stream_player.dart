import 'dart:typed_data';

// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

import 'web_pcm_stream_backend_stub.dart'
    if (dart.library.js_interop) 'web_pcm_stream_backend_web.dart';

/// Thrown when the host has no `fah/stream_audio` implementation (e.g. web
/// or an older host build); callers fall back to chunked playback.
class StreamAudioUnavailableException implements Exception {
  const StreamAudioUnavailableException([this.message = 'unavailable']);

  final String message;

  @override
  String toString() => 'StreamAudioUnavailableException: $message';
}

/// Returns the raw PCM16 payload of a streamed chunk.
///
/// Live TTS chunks still arrive as RIFF/WAVE files (the chunked fallback
/// needs the 44-byte header); streaming native graphs must receive only the
/// `data` payload — a header fed as PCM samples is an audible click at every
/// chunk boundary. Raw PCM chunks pass through unchanged.
Uint8List pcmPayloadFromChunk(Uint8List bytes) {
  if (bytes.length < 44 ||
      bytes[0] != 0x52 ||
      bytes[1] != 0x49 ||
      bytes[2] != 0x46 ||
      bytes[3] != 0x46 ||
      bytes[8] != 0x57 ||
      bytes[9] != 0x41 ||
      bytes[10] != 0x56 ||
      bytes[11] != 0x45) {
    return bytes;
  }
  final view = ByteData.sublistView(bytes);
  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final id = String.fromCharCodes(bytes, offset, offset + 4);
    final size = view.getUint32(offset + 4, Endian.little);
    final start = offset + 8;
    if (id == 'data') {
      final end = size == 0xFFFFFFFF || start + size > bytes.length
          ? bytes.length
          : start + size;
      return Uint8List.sublistView(bytes, start, end);
    }
    offset = start + size + (size.isOdd ? 1 : 0);
  }
  return bytes;
}

/// One continuous streaming PCM16 player backed by the host's native audio
/// graph (`AVAudioEngine` on macOS/iOS, `AudioTrack` on Android).
///
/// Unlike a file player (`audioplayers`), [push] only enqueues a frame — it
/// does not restart playback, so consecutive frames are seamless. Call
/// [start] once per utterance/session, [push] as frames arrive, [drain] at
/// the end of the utterance, and [stop] on barge-in/teardown.
class PcmStreamPlayer {
  PcmStreamPlayer({MethodChannel? channel, this.streamId = 'default'})
    : _channel = channel ?? const MethodChannel('fah/stream_audio'),
      _web = channel == null && kIsWeb ? createWebPcmStreamBackend() : null;

  final MethodChannel _channel;

  /// Independent playback stream id. Voice agents each own one so two live
  /// agents can speak concurrently (the native host keeps a separate graph
  /// per stream and mixes them, instead of appending both PCM feeds into
  /// one sequential queue).
  final String streamId;

  /// Browser sink (Web Audio). Null on native platforms and when a test
  /// injects its own [MethodChannel].
  final WebPcmStreamBackend? _web;

  var _started = false;

  /// True after [start] succeeded on this player instance.
  bool get isStarted => _web?.isStarted ?? _started;

  /// Cumulative playback underrun count reported by the web timeline (0 on native).
  int get underruns => _web?.underruns ?? 0;

  Future<void> _invoke(String method, [Object? arguments]) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException catch (error) {
      throw StreamAudioUnavailableException(error.message ?? 'missing plugin');
    }
  }

  /// Initializes/resumes the native streaming graph for 24 kHz mono PCM16.
  Future<void> start({
    int sampleRate = 24000,
    int channels = 1,
    double speed = 1.0,
  }) async {
    final web = _web;
    if (web != null)
      return web.start(
        sampleRate: sampleRate,
        channels: channels,
        speed: speed,
      );
    await _invoke('start', {
      'sampleRate': sampleRate,
      'channels': channels,
      'speed': speed,
      'streamId': streamId,
    });
    _started = true;
  }

  /// Pauses this stream's playback, keeping already-enqueued frames queued.
  Future<void> pause() {
    final web = _web;
    if (web != null) return web.pause();
    return _invoke('pause', {'streamId': streamId});
  }

  /// Resumes this stream after [pause], continuing queued frames.
  Future<void> resume() {
    final web = _web;
    if (web != null) return web.resume();
    return _invoke('resume', {'streamId': streamId});
  }

  /// Enqueues one PCM16 LE frame without waiting for it to play.
  Future<void> push(Uint8List pcm16) async {
    final web = _web;
    if (web != null) return web.push(pcm16);
    if (!_started) {
      await start();
    }
    await _invoke('push', {'streamId': streamId, 'pcm': pcm16});
  }

  /// Resolves when every frame pushed so far has finished playing.
  Future<void> drain() {
    final web = _web;
    if (web != null) return web.drain();
    return _invoke('drain', {'streamId': streamId});
  }

  /// Stops playback immediately and drops queued frames (barge-in).
  Future<void> stop() async {
    final web = _web;
    if (web != null) return web.stop();
    _started = false;
    await _invoke('stop', {'streamId': streamId});
  }

  /// Sets the output gain (0.0–1.0); used to duck TTS while the barge-in
  /// monitor listens for the user's voice.
  Future<void> setVolume(double volume) async {
    final web = _web;
    if (web != null) return web.setVolume(volume);
    await _invoke('setVolume', {
      'volume': volume.clamp(0.0, 1.0),
      'streamId': streamId,
    });
  }

  /// Updates the live playback rate (0.5–2.0×).
  Future<void> setSpeed(double speed) async {
    final web = _web;
    if (web != null) return web.setSpeed(speed);
    await _invoke('setSpeed', {
      'speed': speed.clamp(0.5, 2.0),
      'streamId': streamId,
    });
  }
}
