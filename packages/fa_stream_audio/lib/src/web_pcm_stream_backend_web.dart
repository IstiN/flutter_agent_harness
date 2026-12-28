// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'pcm_stream_timeline.dart';

/// Web implementation of the streaming PCM player (Web Audio API).
///
/// Browsers have no `fah/stream_audio` platform channel, so live TTS used
/// to fall back to playing every ~8 KiB (~171 ms) WAV frame through
/// `audioplayers` one after another. Each frame paid a `setSource` +
/// `resume` reload (~110-190 ms in production logs), which was heard as
/// stuttering. This sink schedules every PCM frame on one [web.AudioContext]
/// exactly where the previous frame ends, so playback is gapless.
final class WebPcmStreamBackend {
  static web.AudioContext? _sharedContext;

  web.AudioContext? _context;
  web.GainNode? _gain;
  final PcmStreamTimeline _timeline = PcmStreamTimeline();
  PcmStreamPrebuffer _prebuffer = PcmStreamPrebuffer();
  final List<_Scheduled> _scheduled = [];
  List<PcmSegment> _pausedQueue = [];
  int _sampleRate = 24000;
  double _volume = 1.0;
  bool _started = false;
  bool _paused = false;
  int _generation = 0;

  bool get isStarted => _started;
  int get underruns => _timeline.underruns;

  Future<web.AudioContext> _ensureContext() async {
    var context = _sharedContext;
    if (context == null) {
      context = web.AudioContext();
      _sharedContext = context;
    }
    if (context.state == 'suspended') {
      try {
        await context.resume().toDart;
      } on Object {
        // Autoplay policy: playback starts once the page gets a gesture.
      }
    }
    return context;
  }

  Future<void> start({
    int sampleRate = 24000,
    int channels = 1,
    double speed = 1.0,
  }) async {
    _sampleRate = sampleRate;
    final context = await _ensureContext();
    _context = context;
    if (_gain == null) {
      final gain = context.createGain();
      gain.gain.value = _volume;
      gain.connect(context.destination);
      _gain = gain;
    }
    if (_prebuffer.sampleRate != sampleRate) {
      _prebuffer = PcmStreamPrebuffer(sampleRate: sampleRate);
    }
    _timeline.speed = speed;
    _started = true;
  }

  Future<void> push(Uint8List pcm16) async {
    if (!_started) await start(sampleRate: _sampleRate);
    final samples = pcm16LeToFloat32(pcm16);
    if (samples.isEmpty) return;
    if (_paused) {
      _pausedQueue.add(PcmSegment(samples));
      return;
    }
    final now = _context?.currentTime ?? 0;
    final timelineActive =
        _timeline.remainingSeconds(now) > _timeline.underrunSlackSeconds;
    final ready = _prebuffer.add(
      PcmSegment(samples),
      timelineActive: timelineActive,
      speed: _timeline.speed,
    );
    for (final segment in ready) {
      _schedule(segment);
    }
  }

  void _schedule(PcmSegment segment) {
    final context = _context;
    final gain = _gain;
    if (context == null || gain == null) return;
    final length = segment.remaining;
    if (length <= 0) return;
    final buffer = context.createBuffer(1, length, _sampleRate);
    final data = segment.offset == 0
        ? segment.samples
        : Float32List.sublistView(segment.samples, segment.offset);
    buffer.copyToChannel(data.toJS, 0);
    final source = context.createBufferSource();
    source.buffer = buffer;
    source.playbackRate.value = _timeline.speed;
    source.connect(gain);
    final now = context.currentTime;
    final start = _timeline.schedule(now, length);
    source.start(start);
    final entry = _Scheduled(source, segment, start);
    _scheduled.add(entry);
    final generation = _generation;
    source.onended = ((web.Event _) {
      if (generation != _generation) return;
      _scheduled.remove(entry);
    }).toJS;
  }

  Future<void> drain() async {
    if (!_paused) {
      for (final segment in _prebuffer.flush()) {
        _schedule(segment);
      }
    }
    while (true) {
      if (_paused) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        continue;
      }
      if (_prebuffer.hasPending) {
        for (final segment in _prebuffer.flush()) {
          _schedule(segment);
        }
      }
      final context = _context;
      if (context == null || !_started) {
        _prebuffer.reset();
        return;
      }
      final remaining = _timeline.remainingSeconds(context.currentTime);
      if (remaining <= 0) {
        _prebuffer.reset();
        return;
      }
      final ms = (remaining * 1000).ceil().clamp(5, 100);
      await Future<void>.delayed(Duration(milliseconds: ms));
    }
  }

  Future<void> pause() async {
    if (_paused || !_started) return;
    _paused = true;
    final context = _context;
    final now = context?.currentTime ?? 0;
    final kept = unplayedSegments(
      [for (final s in _scheduled) s.segment],
      [for (final s in _scheduled) s.start],
      now,
      _timeline,
    );
    final buffered = _prebuffer.flush();
    _prebuffer.reset();
    _stopSources();
    _pausedQueue = [...kept, ...buffered, ..._pausedQueue];
    _timeline.reset();
  }

  Future<void> resume() async {
    if (!_paused) return;
    _paused = false;
    final context = await _ensureContext();
    _context = context;
    final queued = _pausedQueue;
    _pausedQueue = [];
    for (final segment in queued) {
      _schedule(segment);
    }
  }

  Future<void> stop() async {
    _generation++;
    _prebuffer.reset();
    _stopSources();
    _pausedQueue = [];
    _paused = false;
    _timeline.reset();
    _started = false;
  }

  void _stopSources() {
    _generation++;
    for (final entry in List.of(_scheduled)) {
      try {
        entry.source.onended = null;
        entry.source.stop();
      } on Object {
        // Already ended.
      }
      try {
        entry.source.disconnect();
      } on Object {
        // Best effort.
      }
    }
    _scheduled.clear();
  }

  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0).toDouble();
    final gain = _gain;
    if (gain != null) gain.gain.value = _volume;
  }

  Future<void> setSpeed(double speed) async {
    final next = speed.clamp(0.5, 2.0).toDouble();
    if (next == _timeline.speed) return;
    // Re-anchor: whatever is still queued keeps its audio, but plays at the
    // new rate from here on. Already scheduled sources are updated in place
    // and the remaining timeline is rescaled.
    final context = _context;
    if (context != null && !_paused) {
      final now = context.currentTime;
      final kept = unplayedSegments(
        [for (final s in _scheduled) s.segment],
        [for (final s in _scheduled) s.start],
        now,
        _timeline,
      );
      _stopSources();
      _timeline.speed = next;
      _timeline.reset();
      for (final segment in kept) {
        _schedule(segment);
      }
      return;
    }
    _timeline.speed = next;
  }
}

final class _Scheduled {
  _Scheduled(this.source, this.segment, this.start);

  final web.AudioBufferSourceNode source;
  final PcmSegment segment;
  final double start;
}

/// Creates the web backend.
WebPcmStreamBackend? createWebPcmStreamBackend() => WebPcmStreamBackend();
