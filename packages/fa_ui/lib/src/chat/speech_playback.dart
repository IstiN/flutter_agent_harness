// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

/// Plays synthesized speech bytes returned by [FaChatSpeech.synthesize].
///
/// A single process-wide player: starting a new utterance stops the
/// previous one instead of overlapping two voices. [activeOwner] publishes
/// which UI action is currently speaking so its button can flip to a stop
/// (pause) icon and other buttons can reset to the speaker icon.
/// Sniffs a MIME type from common speech payload magic bytes.
///
/// The macOS/iOS audio backend needs the media type for in-memory bytes
/// (it writes a temp file without an extension), so WAV/MP3/OGG/FLAC
/// replies otherwise fail with `AVPlayerItem.Status.failed`.
String? faSpeechMimeType(Uint8List bytes) {
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x41 &&
      bytes[10] == 0x56 &&
      bytes[11] == 0x45) {
    return 'audio/wav';
  }
  if (bytes.length >= 4 &&
      bytes[0] == 0x4F &&
      bytes[1] == 0x67 &&
      bytes[2] == 0x67 &&
      bytes[3] == 0x53) {
    return 'audio/ogg';
  }
  if (bytes.length >= 4 &&
      bytes[0] == 0x66 &&
      bytes[1] == 0x4C &&
      bytes[2] == 0x61 &&
      bytes[3] == 0x43) {
    return 'audio/flac';
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0x49 &&
      bytes[1] == 0x44 &&
      bytes[2] == 0x33) {
    return 'audio/mpeg';
  }
  if (bytes.length >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0) {
    return 'audio/mpeg';
  }
  return null;
}

final class FaSpeechPlayback {
  static final AudioPlayer _player = AudioPlayer();

  /// The owner currently playing speech, or null when idle. The owner is
  /// the calling widget State (`identical` comparison).
  static final ValueNotifier<Object?> activeOwner = ValueNotifier<Object?>(
    null,
  );

  static StreamSubscription<void>? _completeSub;
  static StreamSubscription<PlayerState>? _stateSub;
  static Completer<void>? _playDone;
  static var _playing = false;
  static var _playStarted = false;

  /// Identity of the utterance currently playing: a new play/stop mints a
  /// fresh token so an in-flight chunk pipeline stops pulling the stream.
  static Object? _playToken;

  /// Completed by `onPlayerComplete` (or by a cancel) for the chunk that is
  /// playing right now; null for a single-shot [playBytes] utterance.
  static Completer<void>? _chunkDone;

  static void _completePlayback() {
    _playStarted = false;
    final done = _playDone;
    _playDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  /// Cancels an in-flight chunk pipeline (wakes its wait for completion so
  /// the loop exits on the token check), and releases any voice
  /// [playBytesAndWait] waiter so a replacing utterance cannot park it.
  static void _cancelPipeline() {
    _playToken = null;
    _playing = false;
    final done = _chunkDone;
    _chunkDone = null;
    if (done != null && !done.isCompleted) done.complete();
    _completePlayback();
  }

  static void _ensureListener() {
    _completeSub ??= _player.onPlayerComplete.listen((_) {
      final done = _chunkDone;
      if (done != null) {
        _chunkDone = null;
        if (!done.isCompleted) done.complete();
        return;
      }
      _playing = false;
      _completePlayback();
      activeOwner.value = null;
    });
    _stateSub ??= _player.onPlayerStateChanged.listen((state) {
      // An async playback failure (route change, audio-session
      // interruption, codec error) reaches stopped/completed WITHOUT
      // onPlayerComplete; release the waiter so the sentence queue and
      // turn do not park forever. Ignore pre-start stopped events emitted
      // while setSource() is still loading the bytes.
      if (!_playing || !_playStarted || _playDone == null) return;
      if (state == PlayerState.stopped || state == PlayerState.completed) {
        _playing = false;
        _completePlayback();
        activeOwner.value = null;
      }
    });
  }

  /// Stops any current speech and plays [bytes] for [owner].
  static Future<void> playBytes(Uint8List bytes, {Object? owner}) async {
    _ensureListener();
    _cancelPipeline();
    await _player.stop();
    activeOwner.value = owner;
    try {
      await _player.setSource(
        BytesSource(bytes, mimeType: faSpeechMimeType(bytes)),
      );
      await _player.resume();
      try {
        await _player.setPlaybackRate(1.0);
      } on Object {
        // Best effort — some backends reject rate changes.
      }
    } on Object {
      if (identical(activeOwner.value, owner)) activeOwner.value = null;
      rethrow;
    }
  }

  /// Plays a stream of audio chunks in order for [owner]: the first chunk
  /// starts as soon as it arrives (the caller's busy state covers that
  /// wait), and the remaining chunks are pulled lazily while the previous
  /// one is playing. Returns after playback of the first chunk starts.
  static Future<void> playStream(
    Stream<Uint8List> chunks, {
    Object? owner,
  }) async {
    _ensureListener();
    _cancelPipeline();
    await _player.stop();
    final token = Object();
    _playToken = token;
    activeOwner.value = owner;
    final iterator = StreamIterator<Uint8List>(chunks);
    final hasFirst = await iterator.moveNext();
    if (!identical(_playToken, token)) {
      await iterator.cancel();
      return;
    }
    if (!hasFirst) {
      if (identical(activeOwner.value, owner)) activeOwner.value = null;
      await iterator.cancel();
      return;
    }
    final done = Completer<void>();
    _chunkDone = done;
    try {
      await _player.setSource(
        BytesSource(
          iterator.current,
          mimeType: faSpeechMimeType(iterator.current),
        ),
      );
      await _player.resume();
    } on Object {
      _cancelPipeline();
      await iterator.cancel();
      if (identical(activeOwner.value, owner)) activeOwner.value = null;
      rethrow;
    }
    unawaited(_playRest(iterator, token, owner, done));
  }

  static Future<void> _playRest(
    StreamIterator<Uint8List> iterator,
    Object token,
    Object? owner,
    Completer<void> firstDone,
  ) async {
    try {
      var done = firstDone;
      while (identical(_playToken, token)) {
        await done.future;
        if (!identical(_playToken, token)) break;
        final hasNext = await iterator.moveNext();
        if (!identical(_playToken, token)) break;
        if (!hasNext) {
          _playToken = null;
          if (identical(activeOwner.value, owner)) activeOwner.value = null;
          break;
        }
        done = Completer<void>();
        _chunkDone = done;
        await _player.setSource(
          BytesSource(
            iterator.current,
            mimeType: faSpeechMimeType(iterator.current),
          ),
        );
        await _player.resume();
      }
    } on Object {
      // Mid-stream playback/synthesis failure: reset the state silently; the
      // message action falls back to the idle speaker icon.
      if (identical(_playToken, token)) {
        _playToken = null;
        if (identical(activeOwner.value, owner)) activeOwner.value = null;
      }
    } finally {
      await iterator.cancel();
    }
  }

  /// Plays [bytes] and completes when playback finishes or is stopped.
  ///
  /// Voice2Voice uses this to serialize sentence playback; [stop] completes
  /// the wait so barge-in never hangs the speaker queue.
  static Future<void> playBytesAndWait(
    Uint8List bytes, {
    Object? owner,
    double speed = 1.0,
  }) async {
    _ensureListener();
    final wasPlaying = _playing;
    _cancelPipeline();
    // The previous chunk normally ended naturally: skip the costly stop()
    // round-trip so consecutive voice chunks butt up against each other.
    // Only an actually playing owner is interrupted (barge-in/new source).
    if (wasPlaying) await _player.stop();
    _playing = true;
    _playStarted = false;
    final done = Completer<void>();
    _playDone = done;
    activeOwner.value = owner;
    final sw = Stopwatch()..start();
    try {
      await _player.setSource(
        BytesSource(bytes, mimeType: faSpeechMimeType(bytes)),
      );
    } on Object {
      _playing = false;
      _completePlayback();
      if (identical(activeOwner.value, owner)) activeOwner.value = null;
      rethrow;
    }
    final setMs = sw.elapsedMilliseconds;
    try {
      await _player.resume();
      // audioplayers requires setPlaybackRate after resume(); this is the
      // live-voice speed slider (0.5x–2.0x). Best effort on backends that
      // reject rate changes.
      try {
        await _player.setPlaybackRate(speed.clamp(0.5, 2.0));
      } on Object {
        // Keep normal-speed playback rather than failing the turn.
      }
    } on Object {
      _playing = false;
      _completePlayback();
      if (identical(activeOwner.value, owner)) activeOwner.value = null;
      rethrow;
    }
    _playStarted = true;
    debugPrint(
      '[speech] audio_start set_source_ms=$setMs '
      'resume_ms=${sw.elapsedMilliseconds - setMs} '
      'speed=${speed.toStringAsFixed(1)} bytes=${bytes.length}',
    );
    await done.future;
    debugPrint(
      '[speech] done elapsed_ms=${sw.elapsedMilliseconds} bytes=${bytes.length}',
    );
  }

  /// Stops the current speech utterance (no-op when idle) and clears the
  /// active owner so the speaker icon returns to idle.
  static Future<void> stop() async {
    _cancelPipeline();
    await _player.stop();
    activeOwner.value = null;
  }
}
