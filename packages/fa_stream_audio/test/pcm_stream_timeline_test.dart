// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:fa_stream_audio/src/pcm_stream_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // 8192-byte AIIN TTS frame = 4096 samples = 170.67 ms at 24 kHz.
  const frameSamples = 4096;
  const frameSeconds = frameSamples / 24000;

  test('consecutive chunks are scheduled back-to-back (gapless)', () {
    final timeline = PcmStreamTimeline();
    // All frames of a turn arrive within ~0.5 s, faster than playback.
    final starts = <double>[];
    for (var i = 0; i < 11; i++) {
      starts.add(timeline.schedule(1.0 + i * 0.006, frameSamples));
    }
    expect(starts.first, closeTo(1.04, 1e-9));
    for (var i = 1; i < starts.length; i++) {
      expect(starts[i] - starts[i - 1], closeTo(frameSeconds, 1e-9));
    }
    expect(timeline.underruns, 0);
    // 11 frames of 170.67 ms play in ~1.877 s instead of ~3.3 s of
    // sequential audioplayers reloads.
    expect(timeline.endTime - starts.first, closeTo(11 * frameSeconds, 1e-9));
  });

  test(
    'a chunk arriving after playback ran dry restarts with a small lead',
    () {
      final timeline = PcmStreamTimeline();
      timeline.schedule(0, frameSamples);
      final end = timeline.endTime;
      final start = timeline.schedule(end + 0.5, frameSamples);
      expect(start, closeTo(end + 0.5 + 0.04, 1e-9));
      expect(timeline.underruns, 1);
    },
  );

  test('speed scales the scheduled duration', () {
    final timeline = PcmStreamTimeline()..speed = 2.0;
    final a = timeline.schedule(0, frameSamples);
    final b = timeline.schedule(0, frameSamples);
    expect(b - a, closeTo(frameSeconds / 2, 1e-9));
  });

  test('pcm16LeToFloat32 decodes little-endian samples and drops odd tail', () {
    final bytes = Uint8List.fromList([
      0x00,
      0x00,
      0xFF,
      0x7F,
      0x00,
      0x80,
      0x12,
    ]);
    final out = pcm16LeToFloat32(bytes);
    expect(out.length, 3);
    expect(out[0], 0);
    expect(out[1], closeTo(32767 / 32768, 1e-9));
    expect(out[2], -1);
  });

  test('pause keeps only the unplayed tail of scheduled segments', () {
    final timeline = PcmStreamTimeline();
    final a = PcmSegment(Float32List(frameSamples));
    final b = PcmSegment(Float32List(frameSamples));
    final c = PcmSegment(Float32List(frameSamples));
    final starts = <double>[];
    for (final _ in [a, b, c]) {
      starts.add(timeline.schedule(0, frameSamples));
    }
    // Pause halfway through the second segment.
    final now = starts[1] + frameSeconds / 2;
    final kept = unplayedSegments([a, b, c], starts, now, timeline);
    expect(kept.length, 2);
    expect(kept[0].offset, closeTo(frameSamples / 2, 1));
    expect(kept[1].offset, 0);
    expect(identical(kept[1], c), isTrue);
  });
}
