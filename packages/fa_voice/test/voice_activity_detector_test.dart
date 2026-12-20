import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

import 'test_audio.dart';

void main() {
  group('computeVoiceActivityMetrics', () {
    test('empty and single-sample frames', () {
      expect(computeVoiceActivityMetrics(Uint8List(0)).rms, 0);
      expect(computeVoiceActivityMetrics(Uint8List(1)).rms, 0);
      final one = computeVoiceActivityMetrics(pcm16([1000]));
      expect(one.zcr, 0);
      expect(one.rms, greaterThan(0));
    });

    test('recognises voiced, silent and high-ZCR frames', () {
      final speech = computeVoiceActivityMetrics(speechFrame());
      expect(speech.rms, greaterThan(0.2));
      expect(speech.zcr, lessThan(0.3));
      final silence = computeVoiceActivityMetrics(silenceFrame());
      expect(silence.rms, 0);
      expect(silence.zcr, 0);
      final noise = computeVoiceActivityMetrics(noiseFrame());
      expect(noise.zcr, greaterThan(0.9));
    });
  });

  group('VoiceActivityDetector', () {
    test('requires min speech duration and release duration', () {
      final vad = VoiceActivityDetector(
        config: const VoiceActivityConfig(
          minSpeechDuration: Duration(milliseconds: 60),
          releaseDuration: Duration(milliseconds: 40),
        ),
      );
      final speech = speechFrame();
      final silence = silenceFrame();
      expect(vad.feed(silence, timestamp: Duration.zero).speechActive, isFalse);
      var update = vad.feed(speech, timestamp: Duration.zero);
      expect(update.speechStarted, isFalse);
      update = vad.feed(speech, timestamp: const Duration(milliseconds: 40));
      expect(update.speechStarted, isFalse);
      update = vad.feed(speech, timestamp: const Duration(milliseconds: 60));
      expect(update.speechStarted, isTrue);
      expect(update.speechActive, isTrue);
      update = vad.feed(silence, timestamp: const Duration(milliseconds: 80));
      expect(update.speechEnded, isFalse);
      expect(update.speechActive, isTrue);
      update = vad.feed(silence, timestamp: const Duration(milliseconds: 120));
      expect(update.speechEnded, isTrue);
      expect(update.speechActive, isFalse);
    });

    test('short bursts, gaps and high-ZCR noise never start speech', () {
      final vad = VoiceActivityDetector(
        config: const VoiceActivityConfig(
          minSpeechDuration: Duration(milliseconds: 60),
          releaseDuration: Duration(milliseconds: 40),
        ),
      );
      vad.feed(speechFrame(), timestamp: Duration.zero);
      vad.feed(silenceFrame(), timestamp: const Duration(milliseconds: 20));
      expect(
        vad
            .feed(speechFrame(), timestamp: const Duration(milliseconds: 40))
            .speechStarted,
        isFalse,
      );
      expect(
        vad
            .feed(noiseFrame(), timestamp: const Duration(milliseconds: 100))
            .speechActive,
        isFalse,
      );
    });

    test(
      'a voiced gap shorter than release keeps speech active and resets',
      () {
        final vad = VoiceActivityDetector(
          config: const VoiceActivityConfig(
            minSpeechDuration: Duration(milliseconds: 20),
            releaseDuration: Duration(milliseconds: 40),
          ),
        );
        expect(
          vad.feed(speechFrame(), timestamp: Duration.zero).speechStarted,
          isFalse,
        );
        expect(
          vad
              .feed(speechFrame(), timestamp: const Duration(milliseconds: 20))
              .speechStarted,
          isTrue,
        );
        vad.feed(silenceFrame(), timestamp: const Duration(milliseconds: 40));
        expect(
          vad
              .feed(speechFrame(), timestamp: const Duration(milliseconds: 60))
              .speechActive,
          isTrue,
        );
        vad.feed(silenceFrame(), timestamp: const Duration(milliseconds: 80));
        expect(vad.speechActive, isTrue);
        vad.feed(silenceFrame(), timestamp: const Duration(milliseconds: 100));
        expect(vad.speechActive, isTrue);
        vad.feed(silenceFrame(), timestamp: const Duration(milliseconds: 120));
        expect(vad.speechActive, isFalse);
        vad.reset();
        expect(vad.speechActive, isFalse);
        expect(
          vad
              .feed(speechFrame(), timestamp: const Duration(milliseconds: 200))
              .speechStarted,
          isFalse,
        );
        expect(
          vad
              .feed(speechFrame(), timestamp: const Duration(milliseconds: 220))
              .speechStarted,
          isTrue,
        );
      },
    );
  });
}
