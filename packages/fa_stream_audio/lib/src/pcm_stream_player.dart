// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter/services.dart';

/// Thrown when the host has no `fah/stream_audio` implementation (e.g. web
/// or an older host build); callers fall back to chunked playback.
class StreamAudioUnavailableException implements Exception {
  const StreamAudioUnavailableException([this.message = 'unavailable']);

  final String message;

  @override
  String toString() => 'StreamAudioUnavailableException: $message';
}

/// One continuous streaming PCM16 player backed by the host's native audio
/// graph (`AVAudioEngine` on macOS/iOS, `AudioTrack` on Android).
///
/// Unlike a file player (`audioplayers`), [push] only enqueues a frame — it
/// does not restart playback, so consecutive frames are seamless. Call
/// [start] once per utterance/session, [push] as frames arrive, [drain] at
/// the end of the utterance, and [stop] on barge-in/teardown.
class PcmStreamPlayer {
  PcmStreamPlayer({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('fah/stream_audio');

  final MethodChannel _channel;
  var _started = false;

  /// True after [start] succeeded on this player instance.
  bool get isStarted => _started;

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
    await _invoke('start', {
      'sampleRate': sampleRate,
      'channels': channels,
      'speed': speed,
    });
    _started = true;
  }

  /// Enqueues one PCM16 LE frame without waiting for it to play.
  Future<void> push(Uint8List pcm16) async {
    if (!_started) {
      await start();
    }
    await _invoke('push', pcm16);
  }

  /// Resolves when every frame pushed so far has finished playing.
  Future<void> drain() => _invoke('drain');

  /// Stops playback immediately and drops queued frames (barge-in).
  Future<void> stop() async {
    _started = false;
    await _invoke('stop');
  }

  /// Updates the live playback rate (0.5–2.0×).
  Future<void> setSpeed(double speed) async {
    await _invoke('setSpeed', {'speed': speed.clamp(0.5, 2.0)});
  }
}
