/// False-interruption recovery primitives.
///
/// A barge-in during assistant audio suspends the reply instead of dropping
/// it; the interrupting turn's final transcript decides what happens next.
/// Fewer than [countSpokenWords]-measured words means the interruption was
/// noise, a cough or a filler ("ага") — the reply resumes from the suspension
/// point with a short rewind and a fade-in. A real utterance drops the reply
/// exactly like before.
///
/// Pure Dart: word counting, the resume audio preparation and the decision
/// record are all testable without a clock or a device.
library;

import 'dart:typed_data';

/// Latin, Cyrillic, Greek, Arabic, Hebrew, digits and other letter runs.
final RegExp _wordRegex = RegExp(r'[\p{L}\p{N}]+', unicode: true);

/// CJK ideographs, kana and hangul syllables: those scripts do not separate
/// words with spaces, so each syllable counts as one word on its own.
final RegExp _cjkRegex = RegExp(
  r'[\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uF900-\uFAFF'
  r'\uAC00-\uD7AF]',
);

/// Counts spoken words in [text].
///
/// Unicode letter runs count as one word each; every CJK ideograph/kana/hangul
/// syllable counts as one; punctuation-only transcripts count as 0.
int countSpokenWords(String text) {
  if (text.trim().isEmpty) return 0;
  final cjk = _cjkRegex.allMatches(text).length;
  final rest = cjk == 0 ? text : text.replaceAll(_cjkRegex, ' ');
  return cjk + _wordRegex.allMatches(rest).length;
}

/// Whether [text] counts as a real interruption under [minInterruptionWords].
///
/// `minInterruptionWords <= 0` disables the recovery entirely: every barge-in
/// is real (the pre-recovery behaviour, REG).
bool isRealInterruption(String text, {required int minInterruptionWords}) {
  if (minInterruptionWords <= 0) return true;
  return countSpokenWords(text) >= minInterruptionWords;
}

/// Keeps at most the last [ms] of [pcm16] (16 kHz mono PCM16).
///
/// Used for the replay rewind on resume: a resumed reply never repeats more
/// than [ms] of already played audio.
Uint8List tailPcm16(
  Uint8List pcm16, {
  required int ms,
  int sampleRate = 16000,
}) {
  if (pcm16.isEmpty || ms <= 0) return Uint8List(0);
  final bytes = (ms * sampleRate / 1000).round() * 2;
  if (pcm16.length <= bytes) return Uint8List.fromList(pcm16);
  return Uint8List.fromList(pcm16.sublist(pcm16.length - bytes));
}

/// Applies a linear fade-in over the first [ms] of [pcm16].
///
/// A resumed reply starts mid-waveform; without the ramp the step from silence
/// to the restored sample is an audible click.
Uint8List applyFadeIn(
  Uint8List pcm16, {
  required int ms,
  int sampleRate = 16000,
}) {
  if (pcm16.length <= 2 || ms <= 0) return Uint8List.fromList(pcm16);
  final out = Uint8List.fromList(pcm16);
  final view = ByteData.sublistView(out);
  final samples = out.length ~/ 2;
  final fadeSamples = (ms * sampleRate / 1000).round().clamp(1, samples);
  for (var i = 0; i < fadeSamples; i++) {
    final gain = i / fadeSamples;
    final scaled = (view.getInt16(i * 2, Endian.little) * gain).round();
    view.setInt16(i * 2, scaled.clamp(-32768, 32767), Endian.little);
  }
  return out;
}

/// Decision taken for one interrupting utterance while a reply is suspended.
enum InterruptionDecision {
  /// No reply was suspended: the utterance is an ordinary turn.
  none,

  /// The utterance was too short to be real: the reply resumes (the utterance
  /// closes unanswered and never reaches the model).
  falseInterruption,

  /// A real interruption: the suspended reply is dropped as before.
  realInterruption,
}

/// Decides what a finished interrupting transcript means for a suspended reply.
///
/// [suspended] is false when nothing was held (edge case E2: an interruption
/// while nothing is playing is an ordinary turn).
InterruptionDecision decideInterruption({
  required bool suspended,
  required String transcript,
  required int minInterruptionWords,
}) {
  if (!suspended || minInterruptionWords <= 0) return InterruptionDecision.none;
  return isRealInterruption(transcript, minInterruptionWords: minInterruptionWords)
      ? InterruptionDecision.realInterruption
      : InterruptionDecision.falseInterruption;
}
