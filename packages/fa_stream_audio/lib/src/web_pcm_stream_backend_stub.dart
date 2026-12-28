// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

/// Non-web platforms use the native `fah/stream_audio` channel.
final class WebPcmStreamBackend {
  bool get isStarted => false;
  int get underruns => 0;
  Future<void> start({
    int sampleRate = 24000,
    int channels = 1,
    double speed = 1.0,
  }) async {}
  Future<void> push(Uint8List pcm16) async {}
  Future<void> drain() async {}
  Future<void> pause() async {}
  Future<void> resume() async {}
  Future<void> stop() async {}
  Future<void> setVolume(double volume) async {}
  Future<void> setSpeed(double speed) async {}
}

/// No web backend outside the browser.
WebPcmStreamBackend? createWebPcmStreamBackend() => null;
