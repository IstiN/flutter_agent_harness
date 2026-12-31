// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';

/// Web/no-native stub: there is no ONNX runtime, so the smart-turn scorer is
/// unavailable and [EndOfTurnDetector] falls back to the silence heuristic.
class SmartTurnScorer implements TurnEndScorer {
  /// Creates the stub scorer.
  SmartTurnScorer({this.modelAsset = defaultSmartTurnModelAsset});

  /// Bundled asset path of the Smart Turn model.
  static const String defaultSmartTurnModelAsset =
      'assets/models/smart_turn_v3.onnx';

  /// Asset the native implementation would load.
  final String modelAsset;

  /// Always false on platforms without the ONNX runtime.
  bool get isReady => false;

  @override
  Future<void> init() async {
    throw UnsupportedError('Smart Turn endpointing requires a native platform');
  }

  @override
  void reset() {}

  @override
  Future<double> probability(Uint8List pcm16) async => 0;

  /// Releases nothing: the stub holds no session.
  Future<void> dispose() async {}
}
