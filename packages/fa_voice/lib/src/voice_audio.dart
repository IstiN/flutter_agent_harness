/// PCM16 / WAV primitives for the pure-Dart voice core.
library;

import 'dart:typed_data';

/// Default microphone sample rate used by the voice pipeline (Hz).
const int voicePcmSampleRate = 16000;

/// Default channel count used by the voice pipeline (mono).
const int voicePcmChannels = 1;

/// Bytes in one 16-bit PCM sample.
const int voicePcmBytesPerSample = 2;

/// Byte size of a canonical PCM16 WAV header.
const int wavHeaderBytes = 44;

/// PCM format descriptor shared by the voice core and its platform edges.
final class VoiceAudioFormat {
  /// Creates a PCM format descriptor.
  const VoiceAudioFormat({
    this.sampleRate = voicePcmSampleRate,
    this.channels = voicePcmChannels,
    this.bitsPerSample = 16,
  });

  /// Samples per second.
  final int sampleRate;

  /// Interleaved channel count.
  final int channels;

  /// Bits per sample (PCM16 is 16).
  final int bitsPerSample;

  /// Bytes per sample across all channels.
  int get blockAlign => channels * (bitsPerSample ~/ 8);

  /// Bytes per second of PCM audio.
  int get bytesPerSecond => sampleRate * blockAlign;
}

/// The canonical voice format: PCM16, mono, 16 kHz.
const VoiceAudioFormat defaultVoiceAudioFormat = VoiceAudioFormat();

/// Bounded FIFO byte buffer for PCM frames.
///
/// Old bytes are dropped from the front when [maxBytes] is exceeded, so a
/// long-running microphone stream never grows without bound.
final class PcmRingBuffer {
  /// Creates a ring buffer capped at [maxBytes].
  PcmRingBuffer({this.maxBytes = 16 * 1024 * 64}) : assert(maxBytes > 0);

  /// Maximum retained payload bytes.
  final int maxBytes;

  final List<Uint8List> _chunks = [];
  int _length = 0;

  /// Current retained byte count.
  int get length => _length;

  /// Whether the buffer has no bytes.
  bool get isEmpty => _length == 0;

  /// Appends one frame, trimming the oldest bytes past [maxBytes].
  void add(Uint8List bytes) {
    if (bytes.isEmpty) return;
    _chunks.add(Uint8List.fromList(bytes));
    _length += bytes.length;
    _trim();
  }

  void _trim() {
    while (_length > maxBytes && _chunks.isNotEmpty) {
      final overflow = _length - maxBytes;
      final first = _chunks.first;
      if (first.length <= overflow) {
        _length -= first.length;
        _chunks.removeAt(0);
      } else {
        final remaining = Uint8List.fromList(first.sublist(overflow));
        _chunks[0] = remaining;
        _length -= overflow;
      }
    }
  }

  /// Returns all retained bytes as one contiguous copy.
  Uint8List toBytes() {
    final out = Uint8List(_length);
    var offset = 0;
    for (final chunk in _chunks) {
      out.setRange(offset, offset + chunk.length, chunk);
      offset += chunk.length;
    }
    return out;
  }

  /// Empties the buffer.
  void clear() {
    _chunks.clear();
    _length = 0;
  }
}

/// Encodes little-endian PCM16 [pcmBytes] as a RIFF/WAVE file.
///
/// Pure Dart (no `dart:io`): the bytes are ready for an HTTP upload, a
/// player sink or a temporary file written by a host edge.
Uint8List encodeWavPcm16(
  Uint8List pcmBytes, {
  VoiceAudioFormat format = defaultVoiceAudioFormat,
}) {
  final dataLength = pcmBytes.length;
  final out = Uint8List(wavHeaderBytes + dataLength);
  final header = ByteData.sublistView(out);
  void writeAscii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      out[offset + i] = text.codeUnitAt(i);
    }
  }

  writeAscii(0, 'RIFF');
  header.setUint32(4, 36 + dataLength, Endian.little);
  writeAscii(8, 'WAVE');
  writeAscii(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, format.channels, Endian.little);
  header.setUint32(24, format.sampleRate, Endian.little);
  header.setUint32(28, format.bytesPerSecond, Endian.little);
  header.setUint16(32, format.blockAlign, Endian.little);
  header.setUint16(34, format.bitsPerSample, Endian.little);
  writeAscii(36, 'data');
  header.setUint32(40, dataLength, Endian.little);
  out.setRange(wavHeaderBytes, wavHeaderBytes + dataLength, pcmBytes);
  return out;
}
