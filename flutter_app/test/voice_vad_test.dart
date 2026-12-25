// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:fa/services/voice_vad.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('pipecat-style VAD state machine confirms speech after start window', () {
    final vad = VoiceVadDetector();
    expect(vad.addFrame(0.9, 0.2), VoiceVadState.starting);
    expect(vad.addFrame(0.9, 0.2), VoiceVadState.starting);
    expect(vad.addFrame(0.9, 0.2), VoiceVadState.speaking);
    expect(vad.addFrame(0.1, 0.01), VoiceVadState.stopping);
    for (var i = 0; i < 5; i++) {
      expect(vad.addFrame(0.1, 0.01), VoiceVadState.stopping);
    }
    expect(vad.addFrame(0.1, 0.01), VoiceVadState.quiet);
  });

  test('single-frame click does not confirm speech', () {
    final vad = VoiceVadDetector();
    expect(vad.addFrame(0.9, 0.2), VoiceVadState.starting);
    expect(vad.addFrame(0.1, 0.0), VoiceVadState.quiet);
    expect(vad.addFrame(0.0, 0.0), VoiceVadState.quiet);
  });

  test('volume gate rejects high-confidence silence/echo tail', () {
    final vad = VoiceVadDetector();
    expect(vad.addFrame(0.9, 0.001), VoiceVadState.quiet);
    expect(vad.addFrame(0.9, 0.001), VoiceVadState.quiet);
  });

  test('energy fallback scorer scores loud frames above quiet ones', () async {
    final scorer = EnergyVadScorer();
    await scorer.init();
    final quiet = Uint8List(1024);
    final loud = ByteData(1024);
    for (var i = 0; i < 512; i++) {
      loud.setInt16(i * 2, 8000, Endian.little);
    }
    expect(await scorer.probability(quiet), 0.0);
    expect(await scorer.probability(loud.buffer.asUint8List()), greaterThan(0.8));
  });

  test('pcm16Rms reflects frame amplitude', () {
    final silent = Uint8List(1024);
    final data = ByteData(1024);
    for (var i = 0; i < 512; i++) {
      data.setInt16(i * 2, 16384, Endian.little);
    }
    expect(pcm16Rms(silent), 0.0);
    expect(pcm16Rms(data.buffer.asUint8List()), closeTo(0.5, 0.01));
  });
}
