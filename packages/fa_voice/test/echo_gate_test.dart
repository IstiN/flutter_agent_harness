import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

import 'test_audio.dart';

/// 20 ms of a sine at [hz] (16 kHz).
Uint8List tone(double hz, {int samples = 320, double amplitude = 12000}) {
  final out = <int>[];
  for (var i = 0; i < samples; i++) {
    out.add((math.sin(2 * math.pi * hz * i / 16000) * amplitude).round());
  }
  return pcm16(out);
}

/// Sample-wise mix of two PCM16 buffers (same length).
Uint8List mix(Uint8List a, Uint8List b, {double bGain = 1.0}) {
  final viewA = ByteData.sublistView(a);
  final viewB = ByteData.sublistView(b);
  final n = math.min(a.length, b.length) ~/ 2;
  final out = ByteData(n * 2);
  for (var i = 0; i < n; i++) {
    final v =
        viewA.getInt16(i * 2, Endian.little) +
        viewB.getInt16(i * 2, Endian.little) * bGain;
    out.setInt16(i * 2, v.round().clamp(-32768, 32767), Endian.little);
  }
  return out.buffer.asUint8List();
}

void main() {
  test('passes everything while nothing is playing', () {
    final gate = EchoGate();
    expect(gate.hasReference, isFalse);
    expect(gate.suppresses(speechFrame()), isFalse);
    expect(gate.lastCorrelation, 0);
    expect(gate.suppressedFrames, 0);
  });

  test('suppresses a frame that is our own playback (E5)', () {
    final gate = EchoGate();
    final ref = speechFrame(320);
    gate.noteReference(pcm16(List<int>.filled(320, 0)));
    gate.noteReference(ref);
    expect(gate.hasReference, isTrue);
    expect(
      gate.suppresses(ref),
      isTrue,
      reason: 'a perfectly correlated frame is our own echo',
    );
    expect(gate.lastCorrelation, greaterThan(0.95));
    expect(gate.suppressedFrames, 1);
    expect(gate.examinedFrames, 1);
  });

  test('suppresses the echo that arrives after a playback delay', () {
    final gate = EchoGate();
    final ref = speechFrame(320);
    gate.noteReference(ref);
    // 20 ms of silence between the reference and the echo (room delay).
    gate.noteReference(silenceFrame(320));
    expect(gate.suppresses(ref), isTrue);
    expect(gate.lastCorrelation, greaterThan(0.9));
  });

  test('searches the full maxLagMs range, not just windowMs minus the frame',
      () {
    final gate = EchoGate();
    final ref = speechFrame(320);
    gate.noteReference(ref);
    // 50 ms of delay: beyond windowMs (60) minus the 20 ms frame, which the
    // former reference buffer could not search.
    gate.noteReference(silenceFrame(800));
    expect(gate.suppresses(ref), isTrue);
    expect(gate.lastCorrelation, greaterThan(0.9));
  });

  test('passes uncorrelated double-talk during playback (E5)', () {
    final gate = EchoGate();
    final playback = tone(440);
    gate.noteReference(playback);
    final user = tone(1100);
    expect(
      gate.suppresses(user),
      isFalse,
      reason: 'a different voice is not our own playback',
    );
    expect(gate.lastCorrelation, lessThan(0.65));
  });

  test('passes a user speaking over quiet playback', () {
    final gate = EchoGate();
    final playback = tone(440, amplitude: 1500); // quiet speaker
    gate.noteReference(playback);
    final user = mix(tone(1100), playback, bGain: 0.2);
    expect(gate.suppresses(user), isFalse);
  });

  test('passes silence without counting it as echo', () {
    final gate = EchoGate();
    gate.noteReference(speechFrame(320));
    expect(gate.suppresses(silenceFrame(320)), isFalse);
    expect(gate.lastCorrelation, 0);
    expect(gate.suppressedFrames, 0);
  });

  test('passes frames once the reference is gone', () {
    final gate = EchoGate();
    final ref = speechFrame(320);
    gate.noteReference(ref);
    expect(gate.suppresses(ref), isTrue);
    gate.reset();
    expect(gate.hasReference, isFalse);
    expect(gate.suppresses(ref), isFalse);
  });

  test('the reference window slides: old playback stops suppressing', () {
    final gate = EchoGate(
      config: const EchoGateConfig(windowMs: 40),
    );
    final ref = speechFrame(320);
    gate.noteReference(ref);
    expect(gate.suppresses(ref), isTrue);
    // 200 ms of new (unrelated) playback pushes the old reference out.
    for (var i = 0; i < 10; i++) {
      gate.noteReference(tone(1200));
    }
    expect(gate.suppresses(ref), isFalse);
  });

  test('a frame longer than the reference is inconclusive and passes', () {
    final gate = EchoGate();
    gate.noteReference(speechFrame(64));
    final frame = speechFrame(320);
    expect(gate.suppresses(frame), isFalse);
  });
}
