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
      await _player.setSource(
        BytesSource(bytes, mimeType: faSpeechMimeType(bytes)),
      );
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
    final sw = Stopwatch()..start();
    try {
      await _player.setSource(
        BytesSource(bytes, mimeType: faSpeechMimeType(bytes)),
      );
    } on Object {
      _completePlayback();
      if (identical(activeOwner.value, owner)) activeOwner.value = null;
      rethrow;
    }
    final setMs = sw.elapsedMilliseconds;
    try {
      await _player.resume();
    } on Object {
      _completePlayback();
      if (identical(activeOwner.value, owner)) activeOwner.value = null;
      rethrow;
    }
    debugPrint(
      '[speech] audio_start set_source_ms=$setMs '
      'resume_ms=${sw.elapsedMilliseconds - setMs} '
      'bytes=${bytes.length}',
    );
    await done.future;
    debugPrint(
      '[speech] done elapsed_ms=${sw.elapsedMilliseconds} bytes=${bytes.length}',
    );
  }

  /// Stops the current speech utterance (no-op when idle) and clears the
  /// active owner so the speaker icon returns to idle.
  static Future<void> stop() async {
    await _player.stop();
    _completePlayback();
    activeOwner.value = null;
  }
}
