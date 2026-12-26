// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'voice_vad.dart';

/// Web/no-native stub: the live-voice pipeline falls back to [EnergyVadScorer].
class SileroVadScorer implements VoiceActivityScorer {
  SileroVadScorer({this.modelAsset = 'assets/models/silero_vad.onnx'});

  final String modelAsset;

  @override
  Future<void> init() async {
    throw UnsupportedError('Silero VAD requires a native platform');
  }

  @override
  Future<void> reset() async {}

  @override
  Future<double> probability(Uint8List pcm16) async => 0;

  @override
  Future<void> dispose() async {}
}
