// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

/// Plays synthesized speech bytes returned by [FaChatSpeech.synthesize].
///
/// A single process-wide player: starting a new utterance stops the
/// previous one instead of overlapping two voices. [activeOwner] publishes
/// which UI action is currently speaking so its button can flip to a stop
/// (pause) icon and other buttons can reset to the speaker icon.
final class FaSpeechPlayback {
  static final AudioPlayer _player = AudioPlayer();

  /// The owner currently playing speech, or null when idle. The owner is
  /// the calling widget State (`identical` comparison).
  static final ValueNotifier<Object?> activeOwner = ValueNotifier<Object?>(
    null,
  );

  static StreamSubscription<void>? _completeSub;

  /// Identity of the utterance currently playing: a new play/stop mints a
  /// fresh token so an in-flight chunk pipeline stops pulling the stream.
  static Object? _playToken;

  /// Completed by `onPlayerComplete` (or by a cancel) for the chunk that is
  /// playing right now; null for a single-shot [playBytes] utterance.
  static Completer<void>? _chunkDone;

  static void _ensureListener() {
    _completeSub ??= _player.onPlayerComplete.listen((_) {
      final done = _chunkDone;
      if (done != null) {
        _chunkDone = null;
        if (!done.isCompleted) done.complete();
        return;
      }
      activeOwner.value = null;
    });
  }

  /// Cancels an in-flight chunk pipeline (wakes its wait for completion so
  /// the loop exits on the token check).
  static void _cancelPipeline() {
    _playToken = null;
    final done = _chunkDone;
    _chunkDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  /// Stops any current speech and plays [bytes] for [owner].
  static Future<void> playBytes(Uint8List bytes, {Object? owner}) async {
    _ensureListener();
    _cancelPipeline();
    await _player.stop();
    activeOwner.value = owner;
    try {
      await _player.setSource(BytesSource(bytes));
      await _player.resume();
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
      await _player.setSource(BytesSource(iterator.current));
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
        await _player.setSource(BytesSource(iterator.current));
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

  /// Stops the current speech utterance (no-op when idle) and clears the
  /// active owner so the speaker icon returns to idle.
  static Future<void> stop() async {
    _cancelPipeline();
    await _player.stop();
    activeOwner.value = null;
  }
}
