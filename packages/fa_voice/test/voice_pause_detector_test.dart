import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

void main() {
  test('requires speech before a pause can end the take', () {
    final detector = VoicePauseDetector(
      speechThreshold: 0.25,
      minSpeech: const Duration(milliseconds: 150),
      silence: const Duration(milliseconds: 500),
    );
    for (var i = 0; i < 20; i++) {
      expect(
        detector.addSample(0.1, const Duration(milliseconds: 100)),
        isFalse,
      );
    }
    expect(detector.heardSpeech, isFalse);
    expect(detector.voicedDuration, Duration.zero);
  });

  test('auto-stops after speech followed by the configured pause', () {
    final detector = VoicePauseDetector(
      speechThreshold: 0.25,
      minSpeech: const Duration(milliseconds: 150),
      silence: const Duration(milliseconds: 500),
    );
    expect(detector.addSample(0.5, const Duration(milliseconds: 100)), isFalse);
    expect(detector.addSample(0.5, const Duration(milliseconds: 100)), isFalse);
    expect(detector.voicedDuration, const Duration(milliseconds: 200));
    expect(detector.addSample(0.1, const Duration(milliseconds: 200)), isFalse);
    expect(detector.addSample(0.1, const Duration(milliseconds: 200)), isFalse);
    expect(detector.addSample(0.1, const Duration(milliseconds: 100)), isTrue);
    expect(detector.silenceDuration, const Duration(milliseconds: 500));
  });

  test('a short click below minSpeech never ends the take', () {
    final detector = VoicePauseDetector(
      speechThreshold: 0.25,
      minSpeech: const Duration(milliseconds: 150),
      silence: const Duration(milliseconds: 300),
    );
    expect(detector.addSample(0.8, const Duration(milliseconds: 50)), isFalse);
    for (var i = 0; i < 10; i++) {
      expect(
        detector.addSample(0.0, const Duration(milliseconds: 100)),
        isFalse,
      );
    }
    expect(detector.heardSpeech, isTrue);
    expect(detector.voicedDuration, const Duration(milliseconds: 50));
  });

  test('reset clears speech and silence history', () {
    final detector = VoicePauseDetector(
      minSpeech: const Duration(milliseconds: 100),
      silence: const Duration(milliseconds: 200),
    );
    detector.addSample(0.9, const Duration(milliseconds: 150));
    detector.addSample(0.0, const Duration(milliseconds: 150));
    expect(detector.heardSpeech, isTrue);
    expect(detector.silenceDuration, const Duration(milliseconds: 150));
    detector.reset();
    expect(detector.heardSpeech, isFalse);
    expect(detector.voicedDuration, Duration.zero);
    expect(detector.silenceDuration, Duration.zero);
    expect(detector.addSample(0.0, const Duration(milliseconds: 400)), isFalse);
  });

  test('speech resets the accumulated trailing silence', () {
    final detector = VoicePauseDetector(
      minSpeech: const Duration(milliseconds: 100),
      silence: const Duration(milliseconds: 300),
    );
    detector.addSample(0.7, const Duration(milliseconds: 150));
    detector.addSample(0.0, const Duration(milliseconds: 250));
    expect(detector.addSample(0.7, const Duration(milliseconds: 50)), isFalse);
    expect(detector.silenceDuration, Duration.zero);
    expect(detector.addSample(0.0, const Duration(milliseconds: 250)), isFalse);
    expect(detector.addSample(0.0, const Duration(milliseconds: 50)), isTrue);
  });
  test('transcript-confirmed speech closes after trailing silence', () {
    final detector = VoicePauseDetector(
      speechThreshold: 0.35,
      minSpeech: const Duration(milliseconds: 300),
      minPeak: 0.45,
      silence: const Duration(milliseconds: 500),
    );
    // The mic level never crossed the speech threshold (quiet take), but
    // the live STT transcript proved speech.
    detector.noteSpeech();
    expect(detector.heardSpeech, isTrue);
    expect(
      detector.addSample(0.01, const Duration(milliseconds: 300)),
      isFalse,
    );
    expect(detector.addSample(0.01, const Duration(milliseconds: 200)), isTrue);
    expect(detector.silenceDuration, const Duration(milliseconds: 500));
  });

  test('a noise-only take below minPeak never ends the recording', () {
    final detector = VoicePauseDetector(
      speechThreshold: 0.25,
      minSpeech: const Duration(milliseconds: 100),
      minPeak: 0.45,
      silence: const Duration(milliseconds: 300),
    );
    for (var i = 0; i < 20; i++) {
      expect(
        detector.addSample(0.3, const Duration(milliseconds: 100)),
        isFalse,
      );
    }
    expect(detector.peakLevel, closeTo(0.3, 0.0001));
    expect(detector.heardSpeech, isTrue);
  });
}
