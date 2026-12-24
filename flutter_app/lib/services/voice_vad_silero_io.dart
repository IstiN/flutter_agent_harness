// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:onnxruntime_v2/onnxruntime_v2.dart';

import 'voice_vad.dart';

/// Silero VAD v5 ONNX inference (512 samples / 32 ms at 16 kHz, with the
/// model's recurrent `state` and 64-sample `context`).
class SileroVadScorer implements VoiceActivityScorer {
  SileroVadScorer({this.modelAsset = 'assets/models/silero_vad.onnx'});

  final String modelAsset;
  OrtSession? _session;
  OrtSessionOptions? _options;
  final Float32List _state = Float32List(2 * 128);
  final Float32List _input = Float32List(64 + 512);
  bool _initialized = false;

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
  Future<void> reset() async {
    _state.fillRange(0, _state.length, 0);
    _input.fillRange(0, _input.length, 0);
  }

  @override
  Future<double> probability(Uint8List pcm16) async {
    final session = _session;
    if (!_initialized || session == null || pcm16.length < 1024) return 0;
    final bytes = ByteData.sublistView(pcm16, 0, 1024);
    // input buffer = previous 64 samples (context) + the new 512 samples.
    for (var i = 0; i < 512; i++) {
      _input[64 + i] = bytes.getInt16(i * 2, Endian.little) / 32768.0;
    }
    final inputOrt = OrtValueTensor.createTensorWithDataList(_input, [1, 576]);
    final stateOrt = OrtValueTensor.createTensorWithDataList(_state, [
      2,
      1,
      128,
    ]);
    final srOrt = OrtValueTensor.createTensorWithData(16000);
    final runOptions = OrtRunOptions();
    try {
      final outputs = session.run(
        runOptions,
        {'input': inputOrt, 'state': stateOrt, 'sr': srOrt},
        ['output', 'stateN'],
      );
      if (outputs.isEmpty || outputs[0] == null) return 0;
      final probability = _firstDouble(outputs[0]!.value);
      final nextState = outputs.length > 1 ? outputs[1]?.value : null;
      if (nextState != null) {
        _copyFloats(nextState, _state);
      }
      // Recurrent context: the last 64 samples of the current window.
      for (var i = 0; i < 64; i++) {
        _input[i] = _input[64 + 448 + i];
      }
      for (final output in outputs) {
        output?.release();
      }
      return probability.clamp(0.0, 1.0).toDouble();
    } finally {
      inputOrt.release();
      stateOrt.release();
      srOrt.release();
      runOptions.release();
    }
  }

  static double _firstDouble(dynamic value) {
    if (value is num) return value.toDouble();
    if (value is List && value.isNotEmpty) return _firstDouble(value.first);
    return 0;
  }

  static void _copyFloats(dynamic value, Float32List dst) {
    var index = 0;
    void visit(dynamic v) {
      if (index >= dst.length) return;
      if (v is num) {
        dst[index++] = v.toDouble();
        return;
      }
      if (v is List) {
        for (final item in v) {
          visit(item);
          if (index >= dst.length) return;
        }
      }
    }

    visit(value);
  }

  @override
  Future<void> dispose() async {
    _session?.release();
    _session = null;
    _options?.release();
    _options = null;
    _initialized = false;
  }
}
