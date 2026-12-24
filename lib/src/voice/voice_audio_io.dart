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
Future<VoiceCliAudioEdge?> createCliVoiceAudioEdge({
  bool? isMacOS,
  Future<bool> Function(String tool)? hasTool,
}) async {
  if (!(isMacOS ?? Platform.isMacOS)) return null;
  final probe = hasTool ?? _hasTool;
  if (!await probe('ffmpeg') || !await probe('ffplay')) return null;
  return VoiceCliAudioEdge(
    source: _FfmpegVoiceSource(),
    sink: _FfplayVoiceSink(),
  );
}

/// Incremental PCM16 framer for the CLI ffmpeg capture edge: slices an
/// arbitrarily chunked byte stream into fixed-size 20 ms frames (640 bytes
/// at 16 kHz mono PCM16) and carries any remainder into the next call.
class VoicePcmFramer {
  /// Creates a framer with a frame size in bytes (default 20 ms @ 16 kHz).
  VoicePcmFramer({this.frameBytes = 640})
    : assert(frameBytes > 0, 'frameBytes must be positive');

  /// Bytes per emitted frame.
  final int frameBytes;

  final _pending = BytesBuilder(copy: false);

  /// Adds [bytes] and returns every complete frame now available.
  List<Uint8List> add(List<int> bytes) {
    _pending.add(bytes);
    final frames = <Uint8List>[];
    while (_pending.length >= frameBytes) {
      final all = _pending.takeBytes();
      var offset = 0;
      while (all.length - offset >= frameBytes) {
        frames.add(Uint8List.sublistView(all, offset, offset + frameBytes));
        offset += frameBytes;
      }
      if (offset < all.length) {
        _pending.add(all.sublist(offset));
      }
    }
    return frames;
  }

  /// Drops any buffered partial frame.
  void clear() => _pending.clear();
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
  final _framer = VoicePcmFramer();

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
    for (final frame in _framer.add(bytes)) {
      _controller.add(
        VoiceAudioFrame(frame, timestamp: Duration(milliseconds: _ms)),
      );
      _ms += 20;
    }
  }

  @override
  Future<void> stop() async {
    final process = _process;
    _process = null;
    process?.kill();
    _framer.clear();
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
