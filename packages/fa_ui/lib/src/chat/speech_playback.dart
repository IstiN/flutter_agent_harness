// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';

/// Plays synthesized speech bytes returned by [FaChatSpeech.synthesize].
///
/// A single process-wide player: starting a new utterance stops the
/// previous one instead of overlapping two voices.
final class FaSpeechPlayback {
  static final AudioPlayer _player = AudioPlayer();

  /// Stops any current speech and plays [bytes].
  static Future<void> playBytes(Uint8List bytes) async {
    await _player.stop();
    await _player.setSource(BytesSource(bytes));
    await _player.resume();
  }

  /// Stops the current speech utterance (no-op when idle).
  static Future<void> stop() => _player.stop();
}
