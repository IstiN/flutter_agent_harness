// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Whisper-style log-mel features for the Smart Turn v3 endpointing model.
///
/// Pure Dart port of pipecat's `_whisper_features.py` (itself vendored from
/// `transformers.WhisperFeatureExtractor`): the model expects the same
/// 80-bin Slaney-normalized log-mel spectrogram of the last 8 seconds of
/// 16 kHz mono audio that Whisper uses, flattened in `[1, 80, 800]` order.
///
/// No `dart:io`, no FFI: the DSP runs on the isolate that already holds the
/// audio, and unit tests can check the shape and numeric range without an
/// ONNX runtime.
library;

import 'dart:math' as math;
import 'dart:typed_data';

/// Samples of one model window (8 s at 16 kHz).
const int whisperWindowSamples = 128000;

/// STFT window length.
const int whisperNFft = 400;

/// STFT hop length (10 ms at 16 kHz).
const int whisperHopLength = 160;

/// Mel bins produced per frame.
const int whisperNMels = 80;

/// Frames produced for one [whisperWindowSamples] window.
const int whisperNFrames = 800;

const int _nBins = whisperNFft ~/ 2 + 1;
const double _melFloor = 1e-10;
const double _normVarianceEps = 1e-7;

/// Computes the `[80, 800]` log-mel features of [audio] (16 kHz mono, in
/// `-1..1`), padded with zeros at the end to [whisperWindowSamples] samples.
///
/// The result is flattened row-major: `features[mel * whisperNFrames + frame]`,
/// which is exactly the `[1, 80, 800]` tensor the ONNX model takes.
Float32List whisperLogMelFeatures(Float32List audio) {
  final window = Float32List(whisperWindowSamples);
  final take = math.min(audio.length, whisperWindowSamples);
  window.setRange(0, take, audio);

  // Zero-mean unit-variance normalization happens BEFORE the spectrogram
  // (transformers' do_normalize=True).
  var mean = 0.0;
  for (var i = 0; i < whisperWindowSamples; i++) {
    mean += window[i];
  }
  mean /= whisperWindowSamples;
  var variance = 0.0;
  for (var i = 0; i < whisperWindowSamples; i++) {
    final d = window[i] - mean;
    variance += d * d;
  }
  variance /= whisperWindowSamples;
  final scale = 1.0 / math.sqrt(variance + _normVarianceEps);
  for (var i = 0; i < whisperWindowSamples; i++) {
    window[i] = (window[i] - mean) * scale;
  }

  final hann = _periodicHann(whisperNFft);
  final filters = _melFilters;
  // reflect pad of n_fft // 2 on both sides.
  const pad = whisperNFft ~/ 2;
  final padded = Float32List(whisperWindowSamples + 2 * pad);
  for (var i = 0; i < pad; i++) {
    padded[i] = window[pad - i];
    padded[pad + whisperWindowSamples + i] =
        window[whisperWindowSamples - 2 - i];
  }
  padded.setRange(pad, pad + whisperWindowSamples, window);

  final out = Float32List(whisperNMels * whisperNFrames);
  final spectrum = Float64List(_nBins);
  final frame = Float64List(whisperNFft);
  var maxLog = -double.infinity;

  for (var t = 0; t < whisperNFrames; t++) {
    final offset = t * whisperHopLength;
    for (var i = 0; i < whisperNFft; i++) {
      frame[i] = padded[offset + i] * hann[i];
    }
    _powerSpectrum(frame, spectrum);
    for (var m = 0; m < whisperNMels; m++) {
      var acc = 0.0;
      final base = m * _nBins;
      for (var b = 0; b < _nBins; b++) {
        acc += filters[base + b] * spectrum[b];
      }
      final log = _log10(_melFloor > acc ? _melFloor : acc);
      out[m * whisperNFrames + t] = log;
      if (log > maxLog) maxLog = log;
    }
  }

  final floor = maxLog - 8.0;
  for (var i = 0; i < out.length; i++) {
    final clamped = out[i] < floor ? floor : out[i];
    out[i] = (clamped + 4.0) / 4.0;
  }
  return out;
}

/// Converts little-endian PCM16 [pcm16] to the normalized float samples
/// [whisperLogMelFeatures] expects.
Float32List pcm16ToFloatSamples(Uint8List pcm16) {
  final samples = pcm16.length ~/ 2;
  final out = Float32List(samples);
  final view = ByteData.sublistView(pcm16, 0, samples * 2);
  for (var i = 0; i < samples; i++) {
    out[i] = view.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return out;
}

/// Periodic Hann window (`torch.hann_window` semantics).
Float64List _periodicHann(int n) {
  final out = Float64List(n);
  for (var i = 0; i < n; i++) {
    out[i] = 0.5 - 0.5 * math.cos(2 * math.pi * i / n);
  }
  return out;
}

/// `|rFFT(frame)|^2` for the first `n_fft / 2 + 1` bins (zero-padded radix-2).
void _powerSpectrum(Float64List frame, Float64List out) {
  var n = 1;
  while (n < whisperNFft) {
    n <<= 1;
  }
  final re = Float64List(n);
  final im = Float64List(n);
  re.setRange(0, whisperNFft, frame);
  _fft(re, im);
  for (var b = 0; b < _nBins; b++) {
    out[b] = re[b] * re[b] + im[b] * im[b];
  }
}

/// In-place iterative radix-2 Cooley-Tukey FFT.
void _fft(Float64List re, Float64List im) {
  final n = re.length;
  var j = 0;
  for (var i = 1; i < n; i++) {
    var bit = n >> 1;
    while ((j & bit) != 0) {
      j ^= bit;
      bit >>= 1;
    }
    j ^= bit;
    if (i < j) {
      final tr = re[i];
      re[i] = re[j];
      re[j] = tr;
      final ti = im[i];
      im[i] = im[j];
      im[j] = ti;
    }
  }
  for (var len = 2; len <= n; len <<= 1) {
    final angle = -2 * math.pi / len;
    final wr = math.cos(angle);
    final wi = math.sin(angle);
    for (var i = 0; i < n; i += len) {
      var cr = 1.0;
      var ci = 0.0;
      for (var k = 0; k < len ~/ 2; k++) {
        final a = i + k;
        final b = a + len ~/ 2;
        final xr = re[b] * cr - im[b] * ci;
        final xi = re[b] * ci + im[b] * cr;
        re[b] = re[a] - xr;
        im[b] = im[a] - xi;
        re[a] += xr;
        im[a] += xi;
        final next = cr * wr - ci * wi;
        ci = cr * wi + ci * wr;
        cr = next;
      }
    }
  }
}

double _log10(double value) => math.log(value) / math.ln10;

double _hertzToMelSlaney(double freq) {
  const minLogHertz = 1000.0;
  const minLogMel = 15.0;
  final logstep = 27.0 / math.log(6.4);
  if (freq < minLogHertz) return 3.0 * freq / 200.0;
  return minLogMel + math.log(freq / minLogHertz) * logstep;
}

double _melToHertzSlaney(double mel) {
  const minLogHertz = 1000.0;
  const minLogMel = 15.0;
  final logstep = math.log(6.4) / 27.0;
  if (mel < minLogMel) return 200.0 * mel / 3.0;
  return minLogHertz * math.exp(logstep * (mel - minLogMel));
}

/// Slaney-normalized triangular mel filterbank, laid out `[mel, bin]`.
final Float64List _melFilters = _buildMelFilters();

Float64List _buildMelFilters() {
  final melMin = _hertzToMelSlaney(0.0);
  final melMax = _hertzToMelSlaney(8000.0);
  final melFreqs = List<double>.generate(
    whisperNMels + 2,
    (i) => melMin + (melMax - melMin) * i / (whisperNMels + 1),
  );
  final filterFreqs = [
    for (final mel in melFreqs) _melToHertzSlaney(mel),
  ];
  final fftFreqs = List<double>.generate(
    _nBins,
    (b) => b * 8000.0 / (_nBins - 1),
  );
  final out = Float64List(whisperNMels * _nBins);
  for (var m = 0; m < whisperNMels; m++) {
    final left = filterFreqs[m];
    final center = filterFreqs[m + 1];
    final right = filterFreqs[m + 2];
    final enorm = 2.0 / (right - left);
    for (var b = 0; b < _nBins; b++) {
      final freq = fftFreqs[b];
      final down = (center - freq) / (center - left);
      final up = (freq - center) / (right - center);
      var weight = math.min(down, up);
      if (weight < 0) weight = 0;
      out[m * _nBins + b] = weight * enorm;
    }
  }
  return out;
}
