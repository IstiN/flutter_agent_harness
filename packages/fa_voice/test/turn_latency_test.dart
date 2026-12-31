import 'package:fa_voice/fa_voice.dart';
import 'package:test/test.dart';

Duration _ms(int value) => Duration(milliseconds: value);

void main() {
  group('turn_latency tracker (AC3)', () {
    test('records the five timestamps and derives the stage latencies', () {
      final tracker = TurnLatencyTracker();
      tracker.beginTurn(speechEndedAt: _ms(1000));
      expect(tracker.isTracking, isTrue);
      tracker.markSttFinal(_ms(1200));
      tracker.markLlmFirstToken(_ms(1600));
      tracker.markFirstTtsAudio(_ms(1900));
      tracker.markFirstAudioPlayed(_ms(2100));
      final record = tracker.endTurn(_ms(3000), TurnLatencyStatus.completed);
      expect(record, isNotNull);
      final r = record!;
      expect(r.speechEndedAt, _ms(1000));
      expect(r.sttFinalAt, _ms(1200));
      expect(r.llmFirstTokenAt, _ms(1600));
      expect(r.firstTtsAudioAt, _ms(1900));
      expect(r.firstAudioPlayedAt, _ms(2100));
      expect(r.completedAt, _ms(3000));
      expect(r.status, TurnLatencyStatus.completed);
      expect(r.sttMs, _ms(200));
      expect(r.llmMs, _ms(400));
      expect(r.ttsMs, _ms(300));
      expect(r.speechToAudioMs, _ms(1100));
      expect(r.turnMs, _ms(2000));
      expect(tracker.isTracking, isFalse);
      // A closed turn is not returned twice.
      expect(tracker.endTurn(_ms(4000), TurnLatencyStatus.completed), isNull);
    });

    test('speechToAudioMs falls back to the first TTS audio', () {
      final tracker = TurnLatencyTracker()..beginTurn(speechEndedAt: _ms(0));
      tracker.markFirstTtsAudio(_ms(900));
      expect(tracker.current!.speechToAudioMs, _ms(900));
      tracker.markFirstAudioPlayed(_ms(1100));
      expect(tracker.current!.speechToAudioMs, _ms(1100));
      tracker.markFirstAudioPlayed(_ms(5000));
      expect(
        tracker.current!.speechToAudioMs,
        _ms(1100),
        reason: 'only the FIRST played audio counts',
      );
    });

    test('cancelled, failed and incomplete statuses are recorded', () {
      final tracker = TurnLatencyTracker();
      for (final status in TurnLatencyStatus.values) {
        tracker.beginTurn(speechEndedAt: _ms(0));
        tracker.markSttFinal(_ms(100));
        final record = tracker.endTurn(_ms(500), status);
        expect(record!.status, status);
        expect(record.completedAt, _ms(500));
        expect(record.llmMs, isNull, reason: 'no token was ever produced');
      }
      expect(TurnLatencyStatus.values, [
        TurnLatencyStatus.completed,
        TurnLatencyStatus.cancelled,
        TurnLatencyStatus.failed,
        TurnLatencyStatus.incomplete,
      ]);
    });

    test('tool rounds are counted per turn', () {
      final tracker = TurnLatencyTracker()..beginTurn(speechEndedAt: _ms(0));
      tracker.noteToolRound();
      tracker.noteToolRound();
      expect(tracker.current!.toolRounds, 2);
      final record = tracker.endTurn(_ms(100), TurnLatencyStatus.completed);
      expect(record!.toolRounds, 2);
      tracker.beginTurn(speechEndedAt: _ms(200));
      expect(tracker.current!.toolRounds, 0, reason: 'a new turn resets it');
    });

    test('disabled tracker is a complete no-op', () {
      var emitted = 0;
      final tracker = TurnLatencyTracker(
        enabled: false,
        onTurn: (_) => emitted++,
      );
      tracker.beginTurn(speechEndedAt: _ms(0));
      tracker.markSttFinal(_ms(100));
      tracker.markLlmFirstToken(_ms(200));
      tracker.markFirstTtsAudio(_ms(300));
      tracker.markFirstAudioPlayed(_ms(400));
      tracker.noteToolRound();
      expect(tracker.isTracking, isFalse);
      expect(tracker.current, isNull);
      expect(tracker.endTurn(_ms(500), TurnLatencyStatus.completed), isNull);
      expect(emitted, 0);
      // Turn ids are not even allocated: zero cost on the hot path.
      expect(tracker.turnIndex, 0);
    });

    test('onTurn listener receives every finished turn', () {
      final seen = <TurnLatencyRecord>[];
      final tracker = TurnLatencyTracker(onTurn: seen.add);
      tracker.beginTurn(speechEndedAt: _ms(0));
      tracker.endTurn(_ms(10), TurnLatencyStatus.incomplete);
      tracker.beginTurn(speechEndedAt: _ms(20));
      tracker.endTurn(_ms(30), TurnLatencyStatus.failed);
      expect(seen.map((r) => r.status), [
        TurnLatencyStatus.incomplete,
        TurnLatencyStatus.failed,
      ]);
      expect(tracker.turnIndex, 2);
    });

    test('reset drops the turn in flight without a record', () {
      var emitted = 0;
      final tracker = TurnLatencyTracker(onTurn: (_) => emitted++);
      tracker.beginTurn(speechEndedAt: _ms(0));
      tracker.markSttFinal(_ms(50));
      tracker.reset();
      expect(tracker.isTracking, isFalse);
      expect(tracker.current, isNull);
      expect(tracker.endTurn(_ms(100), TurnLatencyStatus.completed), isNull);
      expect(emitted, 0);
    });

    test('logLine is one structured voice_latency line', () {
      const record = TurnLatencyRecord(
        speechEndedAt: Duration(milliseconds: 1000),
        sttFinalAt: Duration(milliseconds: 1200),
        llmFirstTokenAt: Duration(milliseconds: 1600),
        firstTtsAudioAt: Duration(milliseconds: 1900),
        firstAudioPlayedAt: Duration(milliseconds: 2100),
        completedAt: Duration(milliseconds: 3000),
        status: TurnLatencyStatus.completed,
        toolRounds: 1,
      );
      final line = record.logLine;
      expect(line, startsWith('voice_latency '));
      expect(line, contains('status=completed'));
      expect(line, contains('speech_to_audio_ms=1100'));
      expect(line, contains('stt_ms=200'));
      expect(line, contains('llm_ms=400'));
      expect(line, contains('tts_ms=300'));
      expect(line, contains('turn_ms=2000'));
      expect(line, contains('tool_rounds=1'));
      expect(line.contains('\n'), isFalse);
    });

    test('missing marks produce n/a instead of throwing', () {
      const record = TurnLatencyRecord();
      expect(record.speechToAudioMs, isNull);
      expect(record.logLine, contains('speech_to_audio_ms=n/a'));
      expect(
        record.copyWith(status: TurnLatencyStatus.failed).status,
        TurnLatencyStatus.failed,
      );
    });
  });
}
