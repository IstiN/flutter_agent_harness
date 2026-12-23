// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:onnxruntime/onnxruntime.dart';

/// State of the pipecat-style four-state VAD machine.
enum VoiceVadState { quiet, starting, speaking, stopping }

/// Tuning for [VoiceVadDetector] (seconds of 32 ms frames).
class VoiceVadParams {
  const VoiceVadParams({
    this.confidence = 0.65,
    this.start = const Duration(milliseconds: 96),
    this.stop = const Duration(milliseconds: 200),
    this.minVolume = 0.008,
  });

  final double confidence;
  final Duration start;
  final Duration stop;
  final double minVolume;
}

/// Pipecat's `VADAnalyzer` state machine: QUIET → STARTING → SPEAKING →
/// STOPPING → QUIET, driven by per-frame model confidence and smoothed
/// volume. A short STARTING window rejects single-frame clicks/noise.
class VoiceVadDetector {
  VoiceVadDetector({this.frameDuration = const Duration(milliseconds: 32), this.params = const VoiceVadParams()});

  final Duration frameDuration;
  final VoiceVadParams params;

  VoiceVadState _state = VoiceVadState.quiet;
  int _startingCount = 0;
  int _stoppingCount = 0;

  VoiceVadState get state => _state;

  int get _startFrames => math.max(1, (params.start.inMicroseconds / frameDuration.inMicroseconds).ceil());
  int get _stopFrames => math.max(1, (params.stop.inMicroseconds / frameDuration.inMicroseconds).ceil());

  /// Call once per 32 ms frame with the model probability and RMS volume.
  VoiceVadState addFrame(double confidence, double volume) {
    final speaking = confidence >= params.confidence && volume >= params.minVolume;
    if (speaking) {
      switch (_state) {
        case VoiceVadState.quiet:
          _state = VoiceVadState.starting;
          _startingCount = 1;
        case VoiceVadState.starting:
          _startingCount++;
        case VoiceVadState.stopping:
          _state = VoiceVadState.speaking;
          _stoppingCount = 0;
        case VoiceVadState.speaking:
          break;
      }
    } else {
      switch (_state) {
        case VoiceVadState.quiet:
          break;
        case VoiceVadState.starting:
          _state = VoiceVadState.quiet;
          _startingCount = 0;
        case VoiceVadState.speaking:
          _state = VoiceVadState.stopping;
          _stoppingCount = 1;
        case VoiceVadState.stopping:
          _stoppingCount++;
      }
    }
    if (_state == VoiceVadState.starting && _startingCount >= _startFrames) {
      _state = VoiceVadState.speaking;
      _startingCount = 0;
    }
    if (_state == VoiceVadState.stopping && _stoppingCount >= _stopFrames) {
      _state = VoiceVadState.quiet;
      _stoppingCount = 0;
    }
    return _state;
  }

  void reset() {
    _state = VoiceVadState.quiet;
    _startingCount = 0;
    _stoppingCount = 0;
  }
}

/// Pluggable per-frame voice probability source.
abstract interface class VoiceActivityScorer {
  Future<void> init();
  Future<double> probability(Uint8List pcm16);
  Future<void> reset();
  Future<void> dispose();
}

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
    final stateOrt = OrtValueTensor.createTensorWithDataList(_state, [2, 1, 128]);
    final srOrt = OrtValueTensor.createTensorWithData(16000);
    final runOptions = OrtRunOptions();
    try {
      final outputs = session.run(runOptions, {
        'input': inputOrt,
        'state': stateOrt,
        'sr': srOrt,
      }, ['output', 'stateN']);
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

/// Fallback when the ONNX runtime/model is unavailable: RMS energy mapped to
/// a 0..1 speech probability. Works acceptably once native AEC removes echo.
class EnergyVadScorer implements VoiceActivityScorer {
  @override
  Future<void> init() async {}

  @override
  Future<void> reset() async {}

  @override
  Future<void> dispose() async {}

  @override
  Future<double> probability(Uint8List pcm16) async {
    if (pcm16.length < 2) return 0;
    final bytes = ByteData.sublistView(pcm16);
    final samples = pcm16.length ~/ 2;
    var sum = 0.0;
    for (var i = 0; i < samples; i++) {
      final v = bytes.getInt16(i * 2, Endian.little) / 32768.0;
      sum += v * v;
    }
    final rms = math.sqrt(sum / samples);
    return ((rms - 0.015) / 0.06).clamp(0.0, 1.0).toDouble();
  }
}

/// RMS volume (0..1-ish) of a PCM16 frame, used for the VAD volume gate.
double pcm16Rms(Uint8List pcm16) {
  if (pcm16.length < 2) return 0;
  final bytes = ByteData.sublistView(pcm16);
  final samples = pcm16.length ~/ 2;
  var sum = 0.0;
  for (var i = 0; i < samples; i++) {
    final v = bytes.getInt16(i * 2, Endian.little) / 32768.0;
    sum += v * v;
  }
  return math.sqrt(sum / samples);
}
