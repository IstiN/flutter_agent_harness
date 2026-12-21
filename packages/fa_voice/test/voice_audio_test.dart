import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

void main() {
  group('VoiceAudioFormat', () {
    test('defaults are PCM16 mono 16 kHz', () {
      const f = defaultVoiceAudioFormat;
      expect(f.sampleRate, 16000);
      expect(f.channels, 1);
      expect(f.bitsPerSample, 16);
      expect(f.blockAlign, 2);
      expect(f.bytesPerSecond, 32000);
    });

    test('stereo format scales block align and byte rate', () {
      const f = VoiceAudioFormat(sampleRate: 8000, channels: 2);
      expect(f.blockAlign, 4);
      expect(f.bytesPerSecond, 32000);
    });
  });

  group('PcmRingBuffer', () {
    test('starts empty and ignores empty appends', () {
      final b = PcmRingBuffer(maxBytes: 4);
      expect(b.isEmpty, isTrue);
      expect(b.length, 0);
      b.add(Uint8List(0));
      expect(b.length, 0);
      expect(b.toBytes(), isEmpty);
    });

    test('concatenates frames and trims oldest whole and partial chunks', () {
      final b = PcmRingBuffer(maxBytes: 4);
      b.add(Uint8List.fromList([1, 2]));
      b.add(Uint8List.fromList([3, 4, 5]));
      expect(b.length, 4);
      expect(b.toBytes(), [2, 3, 4, 5]);
      b.add(Uint8List.fromList([6, 7, 8]));
      expect(b.toBytes(), [5, 6, 7, 8]);
      b.clear();
      expect(b.isEmpty, isTrue);
    });

    test('returns an independent copy on toBytes', () {
      final b = PcmRingBuffer();
      b.add(Uint8List.fromList([9, 8]));
      final copy = b.toBytes();
      copy[0] = 0;
      expect(b.toBytes(), [9, 8]);
    });
  });

  group('encodeWavPcm16', () {
    test('writes a valid 44-byte PCM16 header and payload', () {
      final pcm = Uint8List.fromList([1, 2, 3, 4]);
      final wav = encodeWavPcm16(pcm);
      expect(wav.length, wavHeaderBytes + 4);
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
      expect(String.fromCharCodes(wav.sublist(12, 16)), 'fmt ');
      expect(String.fromCharCodes(wav.sublist(36, 40)), 'data');
      final header = ByteData.sublistView(wav);
      expect(header.getUint32(4, Endian.little), 40);
      expect(header.getUint32(16, Endian.little), 16);
      expect(header.getUint16(20, Endian.little), 1);
      expect(header.getUint16(22, Endian.little), 1);
      expect(header.getUint32(24, Endian.little), 16000);
      expect(header.getUint32(28, Endian.little), 32000);
      expect(header.getUint16(32, Endian.little), 2);
      expect(header.getUint16(34, Endian.little), 16);
      expect(header.getUint32(40, Endian.little), 4);
      expect(wav.sublist(44), [1, 2, 3, 4]);
    });

    test('supports custom formats and empty PCM', () {
      final wav = encodeWavPcm16(
        Uint8List(0),
        format: const VoiceAudioFormat(sampleRate: 8000, channels: 2),
      );
      expect(wav.length, wavHeaderBytes);
      final header = ByteData.sublistView(wav);
      expect(header.getUint16(22, Endian.little), 2);
      expect(header.getUint32(24, Endian.little), 8000);
    });
  });

  group('trimWavSilence', () {
    Uint8List wav({
      required int silentHead,
      required int voiced,
      required int silentTail,
    }) {
      final pcm = BytesBuilder();
      void addSilence(int samples) {
        for (var i = 0; i < samples; i++) {
          pcm.add([0, 0]);
        }
      }

      void addTone(int samples) {
        for (var i = 0; i < samples; i++) {
          final v = 10000;
          pcm.add([v & 0xff, (v >> 8) & 0xff]);
        }
      }

      addSilence(silentHead);
      addTone(voiced);
      addSilence(silentTail);
      return encodeWavPcm16(pcm.toBytes());
    }

    test('trims leading/trailing silence with pre/post roll', () {
      final input = wav(silentHead: 16000, voiced: 8000, silentTail: 8000);
      final out = trimWavSilence(input);
      final view = ByteData.sublistView(out);
      final dataLength = view.getUint32(40, Endian.little);
      // 120 ms pre-roll (1920) + 8000 voiced + 250 ms post-roll (4000).
      expect(dataLength, (1920 + 8000 + 4000) * 2);
      expect(out.length, 44 + dataLength);
    });

    test('returns input unchanged when nothing is voiced', () {
      final input = wav(silentHead: 4000, voiced: 0, silentTail: 4000);
      expect(trimWavSilence(input), same(input));
    });

    test('returns input unchanged for non-WAV bytes', () {
      final input = Uint8List.fromList([1, 2, 3, 4, 5]);
      expect(trimWavSilence(input), same(input));
    });
  });
}
