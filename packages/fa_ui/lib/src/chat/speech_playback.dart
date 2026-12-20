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
  static Completer<void>? _playDone;

  static void _completePlayback() {
    final done = _playDone;
    _playDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  static void _ensureListener() {
    _completeSub ??= _player.onPlayerComplete.listen((_) {
      _completePlayback();
      activeOwner.value = null;
    });
  }

  /// Stops any current speech and plays [bytes] for [owner].
  static Future<void> playBytes(Uint8List bytes, {Object? owner}) async {
    _ensureListener();
    _completePlayback();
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

  /// Plays [bytes] and completes when playback finishes or is stopped.
  ///
  /// Voice2Voice uses this to serialize sentence playback; [stop] completes
  /// the wait so barge-in never hangs the speaker queue.
  static Future<void> playBytesAndWait(Uint8List bytes, {Object? owner}) async {
    _ensureListener();
    _completePlayback();
    await _player.stop();
    final done = Completer<void>();
    _playDone = done;
    activeOwner.value = owner;
    try {
      await _player.setSource(BytesSource(bytes));
      await _player.resume();
    } on Object {
      _completePlayback();
      if (identical(activeOwner.value, owner)) activeOwner.value = null;
      rethrow;
    }
    await done.future;
  }

  /// Stops the current speech utterance (no-op when idle) and clears the
  /// active owner so the speaker icon returns to idle.
  static Future<void> stop() async {
    await _player.stop();
    _completePlayback();
    activeOwner.value = null;
  }
}
