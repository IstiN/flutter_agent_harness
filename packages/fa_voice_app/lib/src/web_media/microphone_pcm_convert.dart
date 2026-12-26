import 'dart:math' as math;
import 'dart:typed_data';

/// Resamples mono float samples in [-1, 1] to PCM16 little-endian 16 kHz.
///
/// Browser AudioContexts usually run at 44.1 or 48 kHz. AIIN realtime STT
/// expects PCM16 16 kHz mono, which is also what the native mic tap emits.
final class Pcm16kResampler {
  Pcm16kResampler(this.inputSampleRate);

  final double inputSampleRate;

  /// Position of the next output sample, in input-sample units, relative to
  /// the start of the next input buffer. Negative means it falls between the
  /// previous buffer's last sample and this buffer's first sample.
  double _cursor = 0;
  double _last = 0;
  bool _hasLast = false;

  Uint8List convert(Float32List input) {
    if (input.isEmpty || inputSampleRate <= 0) return Uint8List(0);
    final step = inputSampleRate / 16000.0;
    final out = BytesBuilder(copy: false);
    while (_cursor < input.length) {
      final i0 = _cursor.floor();
      final frac = _cursor - i0;
      final i1 = i0 + 1;
      if (frac > 0 && i1 >= input.length) break;
      final a = i0 < 0 ? (_hasLast ? _last : input[0]) : input[i0];
      final b = i1 < 0 ? a : (i1 >= input.length ? a : input[i1]);
      final sample = a + (b - a) * frac;
      final pcm = (sample.clamp(-1.0, 1.0) * 32767).round();
      out.addByte(pcm & 0xff);
      out.addByte((pcm >> 8) & 0xff);
      _cursor += step;
    }
    _cursor -= input.length;
    _last = input[input.length - 1];
    _hasLast = true;
    return out.takeBytes();
  }
}

/// Normalized mic level matching the native recorders: min(1, rms * 4).
double pcm16Level(Uint8List pcm16) {
  if (pcm16.length < 2) return 0;
  final view = ByteData.sublistView(pcm16);
  final samples = pcm16.length ~/ 2;
  var sum = 0.0;
  for (var i = 0; i < samples; i++) {
    final v = view.getInt16(i * 2, Endian.little) / 32768.0;
    sum += v * v;
  }
  final rms = math.sqrt(sum / samples);
  final level = rms * 4.0;
  return level > 1.0 ? 1.0 : level;
}
