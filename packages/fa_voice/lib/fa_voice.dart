/// Pure-Dart voice2voice primitives for Flutter Agent Harness hosts.
///
/// No Flutter, no `dart:io`, no network: platform edges and provider clients
/// are injected through the interfaces in [VoiceLiveSession].
library;

export 'src/echo_gate.dart';
export 'src/end_of_turn_detector.dart';
export 'src/false_interruption.dart';
export 'src/played_truncate.dart';
export 'src/progressive_transcript.dart';
export 'src/sentence_chunker.dart';
export 'src/turn_end_scorer.dart';
export 'src/turn_latency_tracker.dart';
export 'src/voice_activity_detector.dart';
export 'src/voice_audio.dart';
export 'src/voice_live_session.dart';
export 'src/voice_pause_detector.dart';
export 'src/voice_turn_controller.dart';
export 'src/voice_transcript_sanitizer.dart';
export 'src/voice_speech_sanitizer.dart';
