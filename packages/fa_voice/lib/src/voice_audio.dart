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

  /// Inserts [bytes] ahead of the already-buffered payload (used when a
  /// replayed resume is interrupted again and its held audio must be kept).
  void prepend(Uint8List bytes) {
    if (bytes.isEmpty) return;
    _chunks.insert(0, Uint8List.fromList(bytes));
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

/// Trims leading/trailing silence from a 16-bit PCM RIFF/WAVE file.
///
/// The live recorder starts before the user speaks, so a take can carry
/// seconds of leading silence (and a pause tail). STT latency and upload
/// bytes scale with the clip, so the caller should trim before sending:
/// keep [preRollMs] before the first voiced sample and [postRollMs] after
/// the last one. [threshold] is the absolute normalized amplitude
/// (0..1) that counts as speech. Non-WAV or non-PCM16 input, and takes
/// with no voiced sample above the threshold, are returned unchanged.
Uint8List trimWavSilence(
  Uint8List bytes, {
  double threshold = 0.02,
  int preRollMs = 120,
  int postRollMs = 250,
}) {
  if (bytes.length < wavHeaderBytes) return bytes;
  if (bytes[0] != 0x52 ||
      bytes[1] != 0x49 ||
      bytes[2] != 0x46 ||
      bytes[3] != 0x46) {
    return bytes;
  }
  if (bytes[8] != 0x57 ||
      bytes[9] != 0x41 ||
      bytes[10] != 0x56 ||
      bytes[11] != 0x45) {
    return bytes;
  }
  final view = ByteData.sublistView(bytes);
  int? audioFormat;
  int? channels;
  int? sampleRate;
  int? bitsPerSample;
  int? dataOffset;
  int? dataLength;
  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
    final chunkLength = view.getUint32(offset + 4, Endian.little);
    final body = offset + 8;
    if (id == 'fmt ' && body + 16 <= bytes.length) {
      audioFormat = view.getUint16(body, Endian.little);
      channels = view.getUint16(body + 2, Endian.little);
      sampleRate = view.getUint32(body + 4, Endian.little);
      bitsPerSample = view.getUint16(body + 14, Endian.little);
    } else if (id == 'data') {
      dataOffset = body;
      dataLength = chunkLength.clamp(0, bytes.length - body);
      break;
    }
    offset = body + chunkLength + (chunkLength.isOdd ? 1 : 0);
  }
  if (audioFormat != 1 ||
      bitsPerSample != 16 ||
      channels == null ||
      channels < 1 ||
      sampleRate == null ||
      dataOffset == null ||
      dataLength == null ||
      dataLength < 2) {
    return bytes;
  }
  final blockAlign = channels * 2;
  final sampleCount = dataLength ~/ blockAlign;
  if (sampleCount == 0) return bytes;
  final limit = (threshold * 32767).round();
  var first = -1;
  var last = -1;
  for (var i = 0; i < sampleCount; i++) {
    final sampleAt = dataOffset + i * blockAlign;
    var voiced = false;
    for (var c = 0; c < channels; c++) {
      final value = view.getInt16(sampleAt + c * 2, Endian.little);
      if (value.abs() >= limit) {
        voiced = true;
        break;
      }
    }
    if (voiced) {
      if (first < 0) first = i;
      last = i;
    }
  }
  if (first < 0 || last < 0) return bytes;
  final rate = sampleRate;
  final preSamples = (rate * preRollMs / 1000).round();
  final postSamples = (rate * postRollMs / 1000).round();
  final fromSample = (first - preSamples).clamp(0, sampleCount);
  final toSample = (last + 1 + postSamples).clamp(fromSample, sampleCount);
  if (fromSample == 0 && toSample == sampleCount) return bytes;
  final startByte = dataOffset + fromSample * blockAlign;
  final endByte = dataOffset + toSample * blockAlign;
  final pcm = Uint8List.sublistView(bytes, startByte, endByte);
  return encodeWavPcm16(
    Uint8List.fromList(pcm),
    format: VoiceAudioFormat(
      sampleRate: rate,
      channels: channels,
      bitsPerSample: 16,
    ),
  );
}
