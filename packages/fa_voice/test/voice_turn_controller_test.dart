import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

import 'test_audio.dart';

/// Feeds 20 ms speech frames from [startMs] through [endMs] inclusive.
void _speechFor(VoiceTurnController c, int startMs, int endMs) {
  for (var t = startMs; t <= endMs; t += 20) {
    c.feedAudio(speechFrame(), timestamp: Duration(milliseconds: t));
  }
}

void _silenceFor(VoiceTurnController c, int startMs, int endMs) {
  for (var t = startMs; t <= endMs; t += 20) {
    c.feedAudio(silenceFrame(), timestamp: Duration(milliseconds: t));
  }
}

void main() {
  group('VoiceTurnController', () {
    test('state transitions, idle guard and event stream', () async {
      final c = VoiceTurnController();
      final events = <VoiceTurnEvent>[];
      final sub = c.events.listen(events.add);
      c.feedAudio(speechFrame(), timestamp: Duration.zero);
      expect(c.state, VoiceTurnState.idle);
      expect(events, isEmpty);
      c.startListening();
      c.startListening();
      c.markThinking();
      c.markSpeaking();
      c.stop();
      c.stop();
      expect(events.whereType<VoiceStateChangedEvent>().map((e) => e.state), [
        VoiceTurnState.listening,
        VoiceTurnState.thinking,
        VoiceTurnState.speaking,
        VoiceTurnState.idle,
      ]);
      await sub.cancel();
      await c.dispose();
      c.startListening();
      expect(events.whereType<VoiceStateChangedEvent>().length, 4);
    });

    test('captures an utterance and emits WAV after base silence', () {
      final c = VoiceTurnController();
      final events = <VoiceTurnEvent>[];
      c.events.listen(events.add);
      c.startListening();
      _speechFor(c, 0, 400);
      expect(events.whereType<VoiceSpeechStartedEvent>(), isNotEmpty);
      _silenceFor(c, 420, 980);
      expect(events.whereType<VoiceUtteranceReadyEvent>(), isEmpty);
      _silenceFor(c, 1000, 1000);
      final utterances = events.whereType<VoiceUtteranceReadyEvent>().toList();
      expect(utterances, hasLength(1));
      final wav = utterances.single.wavBytes;
      expect(wav.length, greaterThan(wavHeaderBytes));
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(c.state, VoiceTurnState.thinking);
    });

    test('incomplete partial transcript extends the silence window', () {
      final c = VoiceTurnController();
      final events = <VoiceTurnEvent>[];
      c.events.listen(events.add);
      c.startListening();
      c.updatePartialTranscript('посмотри в файле и');
      _speechFor(c, 0, 220);
      _silenceFor(c, 240, 1600);
      expect(events.whereType<VoiceUtteranceReadyEvent>(), isEmpty);
      _silenceFor(c, 1620, 1620);
      expect(events.whereType<VoiceUtteranceReadyEvent>(), hasLength(1));
    });

    test('barge-in cancels active work and clears the audio buffer', () {
      final c = VoiceTurnController();
      final events = <VoiceTurnEvent>[];
      c.events.listen(events.add);
      c.startListening();
      c.markSpeaking();
      var cancelled = 0;
      void listener() => cancelled++;
      c.addCancelListener(listener);
      _speechFor(c, 0, 200);
      expect(cancelled, 1);
      expect(events.whereType<VoiceBargeInEvent>(), hasLength(1));
      expect(events.whereType<VoiceClearAudioBufferEvent>(), hasLength(1));
      expect(c.state, VoiceTurnState.listening);
      expect(events.whereType<VoiceSpeechStartedEvent>(), hasLength(1));
      c.removeCancelListener(listener);
      c.markSpeaking();
      _speechFor(c, 300, 520);
      expect(cancelled, 1);
    });

    test('barge-in also works while waiting for the agent (thinking)', () {
      final c = VoiceTurnController();
      final events = <VoiceTurnEvent>[];
      c.events.listen(events.add);
      c.startListening();
      c.markThinking();
      _speechFor(c, 0, 200);
      expect(events.whereType<VoiceBargeInEvent>(), hasLength(1));
      expect(c.state, VoiceTurnState.listening);
    });

    test('reset paths and empty capture guard', () async {
      final c = VoiceTurnController();
      final events = <VoiceTurnEvent>[];
      c.events.listen(events.add);
      c.startListening();
      _speechFor(c, 0, 200);
      c.startListening();
      expect(c.state, VoiceTurnState.listening);
      c.stop();
      c.markThinking();
      c.markSpeaking();
      expect(c.state, VoiceTurnState.speaking);
      await c.dispose();
    });
  });
}
