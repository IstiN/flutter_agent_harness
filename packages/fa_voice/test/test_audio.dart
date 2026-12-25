import 'dart:math' as math;
import 'dart:typed_data';

/// Builds little-endian PCM16 bytes from signed 16-bit [samples].
Uint8List pcm16(List<int> samples) {
  final data = ByteData(samples.length * 2);
  for (var i = 0; i < samples.length; i++) {
    data.setInt16(i * 2, samples[i], Endian.little);
  }
  return data.buffer.asUint8List();
}

/// 20 ms of a 440 Hz sine wave (clearly voiced: high RMS, mid ZCR).
Uint8List speechFrame([int samples = 320, double amplitude = 12000]) {
  final out = <int>[];
  for (var i = 0; i < samples; i++) {
    out.add((math.sin(2 * math.pi * 440 * i / 16000) * amplitude).round());
  }
  return pcm16(out);
}

/// 20 ms of silence.
Uint8List silenceFrame([int samples = 320]) =>
    pcm16(List<int>.filled(samples, 0));

/// 20 ms of a click/noise-like alternating signal (high ZCR, rejected).
Uint8List noiseFrame([int samples = 320]) {
  final out = <int>[];
  for (var i = 0; i < samples; i++) {
    out.add(i.isEven ? 20000 : -20000);
  }
  return pcm16(out);
}
