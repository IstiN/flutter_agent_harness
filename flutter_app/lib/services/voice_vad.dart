// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

export 'voice_vad_silero_stub.dart'
    if (dart.library.io) 'voice_vad_silero_io.dart';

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
  VoiceVadDetector({
    this.frameDuration = const Duration(milliseconds: 32),
    this.params = const VoiceVadParams(),
  });

  final Duration frameDuration;
  final VoiceVadParams params;

  VoiceVadState _state = VoiceVadState.quiet;
  int _startingCount = 0;
  int _stoppingCount = 0;

  VoiceVadState get state => _state;

  int get _startFrames => math.max(
    1,
    (params.start.inMicroseconds / frameDuration.inMicroseconds).ceil(),
  );
  int get _stopFrames => math.max(
    1,
    (params.stop.inMicroseconds / frameDuration.inMicroseconds).ceil(),
  );

  /// Call once per 32 ms frame with the model probability and RMS volume.
  VoiceVadState addFrame(double confidence, double volume) {
    final speaking =
        confidence >= params.confidence && volume >= params.minVolume;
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
