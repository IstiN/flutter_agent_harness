/// `dart:io` CLI audio edge: ffmpeg PCM capture + ffplay streaming playback.
///
/// Only exported from `lib/io.dart` (never from the pure-Dart barrel).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';

import 'voice_cli_edge.dart';

/// Returns the macOS ffmpeg/ffplay audio edge, or null when either tool or
/// the platform is unavailable (the CLI shows an actionable message).
Future<VoiceCliAudioEdge?> createCliVoiceAudioEdge() async {
  if (!Platform.isMacOS) return null;
  if (!await _hasTool('ffmpeg') || !await _hasTool('ffplay')) return null;
  return VoiceCliAudioEdge(
    source: _FfmpegVoiceSource(),
    sink: _FfplayVoiceSink(),
  );
}

Future<bool> _hasTool(String tool) async {
  try {
    final result = await Process.run(tool, ['-version']);
    return result.exitCode == 0;
  } on Object {
    return false;
  }
}

final class _FfmpegVoiceSource implements VoiceAudioSource {
  final _controller = StreamController<VoiceAudioFrame>.broadcast();
  Process? _process;
  var _ms = 0;
  final _pending = BytesBuilder(copy: false);

  @override
  Stream<VoiceAudioFrame> get frames => _controller.stream;

  @override
  Future<void> start() async {
    if (_process != null) return;
    final process = await Process.start('ffmpeg', [
      '-hide_banner',
      '-loglevel',
      'error',
      '-f',
      'avfoundation',
      '-i',
      ':0',
      '-f',
      's16le',
      '-ac',
      '1',
      '-ar',
      '16000',
      '-',
    ]);
    _process = process;
    process.stderr.drain<void>();
    process.stdout.listen(
      _onBytes,
      onDone: () {
        _process = null;
      },
    );
    process.exitCode.then((_) {
      _process = null;
    });
  }

  void _onBytes(List<int> bytes) {
    _pending.add(bytes);
    // 20 ms of PCM16 16 kHz = 640 bytes.
    const frameBytes = 640;
    while (_pending.length >= frameBytes) {
      final all = _pending.takeBytes();
      var offset = 0;
      while (all.length - offset >= frameBytes) {
        final frame = Uint8List.sublistView(all, offset, offset + frameBytes);
        _controller.add(
          VoiceAudioFrame(frame, timestamp: Duration(milliseconds: _ms)),
        );
        _ms += 20;
        offset += frameBytes;
      }
      if (offset < all.length) {
        _pending.add(all.sublist(offset));
      }
    }
  }

  @override
  Future<void> stop() async {
    final process = _process;
    _process = null;
    process?.kill();
    _pending.clear();
  }
}

final class _FfplayVoiceSink implements VoiceAudioSink {
  Process? _process;

  Future<Process> _ensure() async {
    final running = _process;
    if (running != null) return running;
    final process = await Process.start('ffplay', [
      '-hide_banner',
      '-loglevel',
      'error',
      '-nodisp',
      '-autoexit',
      '-f',
      's16le',
      '-ac',
      '1',
      '-ar',
      '16000',
      '-',
    ]);
    process.stderr.drain<void>();
    process.exitCode.then((_) {
      if (identical(_process, process)) _process = null;
    });
    _process = process;
    return process;
  }

  @override
  Future<void> play(Uint8List pcm16) async {
    if (pcm16.isEmpty) return;
    try {
      final process = await _ensure();
      process.stdin.add(pcm16);
      await process.stdin.flush();
    } on Object {
      await clear();
    }
  }

  @override
  Future<void> clear() async {
    final process = _process;
    _process = null;
    if (process != null) {
      try {
        process.kill();
      } on Object {
        // Best effort — the playback process may already be gone.
      }
    }
  }
}
