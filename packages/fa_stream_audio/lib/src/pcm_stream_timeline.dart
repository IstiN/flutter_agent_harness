// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

/// Converts little-endian PCM16 mono bytes to float samples in [-1, 1].
/// A trailing odd byte (a split sample) is ignored.
Float32List pcm16LeToFloat32(Uint8List pcm16) {
  final samples = pcm16.length ~/ 2;
  final out = Float32List(samples);
  final view = ByteData.sublistView(pcm16);
  for (var i = 0; i < samples; i++) {
    out[i] = view.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return out;
}

/// One scheduled (or queued while paused) PCM segment.
final class PcmSegment {
  PcmSegment(this.samples, {this.offset = 0});

  final Float32List samples;

  /// Samples already played before a pause cut this segment.
  int offset;

  int get remaining => samples.length - offset;
}

/// Gapless playback timeline for streamed PCM chunks.
///
/// Each pushed chunk is scheduled to start exactly where the previous one
/// ends, so consecutive ~170 ms TTS frames play back-to-back without the
/// per-chunk reload gap of a file player. When the next chunk arrives after
/// the scheduled audio already ran out (network stall / first chunk), it
/// starts a small [leadSeconds] ahead of "now" so the audio thread has time
/// to pick it up; that is the only place a gap is ever inserted.
final class PcmStreamTimeline {
  PcmStreamTimeline({
    this.sampleRate = 24000,
    this.leadSeconds = 0.04,
    this.underrunSlackSeconds = 0.005,
  });

  final int sampleRate;
  final double leadSeconds;
  final double underrunSlackSeconds;

  double _nextStart = 0;
  double _speed = 1.0;
  var _underruns = 0;

  /// Context time at which the last scheduled sample finishes.
  double get endTime => _nextStart;

  /// Number of times a chunk arrived after previously scheduled audio ended.
  int get underruns => _underruns;

  double get speed => _speed;

  set speed(double value) {
    _speed = value.clamp(0.5, 2.0).toDouble();
  }

  /// Wall-clock duration of [samples] samples at the current speed.
  double durationOf(int samples) => samples / sampleRate / _speed;

  /// Returns the context time at which a segment of [samples] samples that
  /// is pushed at [now] must start, and advances the timeline.
  double schedule(double now, int samples) {
    if (_nextStart < now + underrunSlackSeconds) {
      if (_nextStart > 0) _underruns++;
      _nextStart = now + leadSeconds;
    }
    final start = _nextStart;
    _nextStart = start + durationOf(samples);
    return start;
  }

  /// Resets the timeline (stop / new stream).
  void reset() {
    _nextStart = 0;
    _underruns = 0;
  }

  /// Seconds of audio still scheduled after [now].
  double remainingSeconds(double now) =>
      _nextStart > now ? _nextStart - now : 0;
}

/// Cuts the segments that were scheduled on [timeline] down to what has not
/// been played yet at context time [now], for resuming after a pause.
///
/// [starts] holds the scheduled start time of each segment in [segments].
List<PcmSegment> unplayedSegments(
  List<PcmSegment> segments,
  List<double> starts,
  double now,
  PcmStreamTimeline timeline,
) {
  final kept = <PcmSegment>[];
  for (var i = 0; i < segments.length; i++) {
    final segment = segments[i];
    final start = starts[i];
    final playedSeconds = now - start;
    if (playedSeconds <= 0) {
      kept.add(segment);
      continue;
    }
    final playedSamples = (playedSeconds * timeline.speed * timeline.sampleRate)
        .floor();
    if (playedSamples >= segment.remaining) continue;
    kept.add(
      PcmSegment(segment.samples, offset: segment.offset + playedSamples),
    );
  }
  return kept;
}
