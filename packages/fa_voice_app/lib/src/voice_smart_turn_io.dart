// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:onnxruntime_v2/onnxruntime_v2.dart';

import 'voice_smart_turn_features.dart';

/// Smart Turn v3 (pipecat-ai/smart-turn-v3.2) ONNX scorer for the turn-end
/// seam, loaded from a bundled asset through the same `onnxruntime_v2` path as
/// the Silero VAD adapter.
///
/// The model takes Whisper-style log-mel features of the last 8 s of 16 kHz
/// mono audio (`input_features`, `[1, 80, 800]`) and answers one sigmoid
/// probability that the speaker finished the turn.
///
/// A missing asset or runtime failure throws from [init]/[probability];
/// [EndOfTurnDetector] treats that as "scorer unavailable", logs once and
/// falls back to the silence heuristic — a call never fails because of this
/// model (edge case E1).
class SmartTurnScorer implements TurnEndScorer {
  /// Creates the scorer; [modelAsset] is the bundled ONNX asset path.
  SmartTurnScorer({this.modelAsset = defaultSmartTurnModelAsset});

  /// Bundled asset path of the Smart Turn model.
  static const String defaultSmartTurnModelAsset =
      'assets/models/smart_turn_v3.onnx';

  /// Asset the model is loaded from.
  final String modelAsset;

  OrtSession? _session;
  OrtSessionOptions? _options;
  bool _initialized = false;

  /// Whether [init] completed and the session is usable.
  bool get isReady => _initialized && _session != null;

  @override
  Future<void> init() async {
    if (_initialized) return;
    OrtEnv.instance.init();
    final data = await rootBundle.load(modelAsset);
    _options = OrtSessionOptions()
      ..setInterOpNumThreads(1)
      ..setIntraOpNumThreads(1)
      ..setSessionGraphOptimizationLevel(GraphOptimizationLevel.ortEnableAll);
    _session = OrtSession.fromBuffer(data.buffer.asUint8List(), _options!);
    _initialized = true;
  }

  @override
  void reset() {
    // The model is stateless: every score gets the whole (windowed) turn
    // audio, so there is no per-turn recurrent state to clear.
  }

  @override
  Future<double> probability(Uint8List pcm16) async {
    final session = _session;
    if (!_initialized || session == null) {
      throw StateError('SmartTurnScorer.init() was not called');
    }
    if (pcm16.length < 2) return 0;
    final samples = pcm16ToFloatSamples(pcm16);
    // The detector keeps up to 16 s; the model consumes the LAST 8 s.
    final tail = samples.length > whisperWindowSamples
        ? Float32List.sublistView(
            samples,
            samples.length - whisperWindowSamples,
          )
        : samples;
    final features = whisperLogMelFeatures(tail);
    final inputOrt = OrtValueTensor.createTensorWithDataList(features, [
      1,
      whisperNMels,
      whisperNFrames,
    ]);
    final runOptions = OrtRunOptions();
    try {
      final outputs = session.run(
        runOptions,
        {'input_features': inputOrt},
        null,
      );
      if (outputs.isEmpty || outputs[0] == null) return 0;
      final value = _firstDouble(outputs[0]!.value);
      for (final output in outputs) {
        output?.release();
      }
      if (value.isNaN) return 0;
      return value.clamp(0.0, 1.0).toDouble();
    } finally {
      inputOrt.release();
      runOptions.release();
    }
  }

  static double _firstDouble(dynamic value) {
    if (value is num) return value.toDouble();
    if (value is List && value.isNotEmpty) return _firstDouble(value.first);
    return 0;
  }

  /// Releases the ONNX session.
  Future<void> dispose() async {
    _session?.release();
    _session = null;
    _options?.release();
    _options = null;
    _initialized = false;
  }
}
