/// Per-turn latency accounting for a live voice call.
///
/// Pure Dart and clock-free: every mark carries its own timestamp, so hosts
/// and tests drive it deterministically. The tracker never blocks, never
/// reorders audio and is a no-op when [TurnLatencyTracker.enabled] is false
/// (no listener wired), so measuring costs nothing on the hot path.
library;

/// Final status of an assistant turn.
enum TurnLatencyStatus {
  /// The reply was produced and played to the end.
  completed,

  /// The turn was cut short (barge-in, interrupt, stop).
  cancelled,

  /// STT, the agent or TTS failed.
  failed,

  /// The turn ended without an answer (ignored speech, empty reply) or was
  /// superseded before it finished.
  incomplete,
}

/// Recorded timestamps and derived latencies of one assistant turn.
final class TurnLatencyRecord {
  /// Creates a turn record.
  const TurnLatencyRecord({
    this.speechEndedAt,
    this.sttFinalAt,
    this.llmFirstTokenAt,
    this.firstTtsAudioAt,
    this.firstAudioPlayedAt,
    this.completedAt,
    this.status = TurnLatencyStatus.incomplete,
    this.toolRounds = 0,
  });

  /// When the user's speech ended (end-of-turn commit).
  final Duration? speechEndedAt;

  /// When the final STT transcript arrived.
  final Duration? sttFinalAt;

  /// When the agent produced its first token.
  final Duration? llmFirstTokenAt;

  /// When the first TTS audio chunk arrived.
  final Duration? firstTtsAudioAt;

  /// When the first audio was actually played to the user.
  final Duration? firstAudioPlayedAt;

  /// When the turn closed.
  final Duration? completedAt;

  /// How the turn ended.
  final TurnLatencyStatus status;

  /// Number of tool/agent round trips inside this turn.
  final int toolRounds;

  /// STT latency: speech end → final transcript.
  Duration? get sttMs => _span(speechEndedAt, sttFinalAt);

  /// LLM latency: final transcript → first agent token.
  Duration? get llmMs => _span(sttFinalAt, llmFirstTokenAt);

  /// TTS latency: first token → first synthesized audio.
  Duration? get ttsMs => _span(llmFirstTokenAt, firstTtsAudioAt);

  /// End-to-end latency: end of user speech → first audio heard by the user.
  ///
  /// Falls back to [firstTtsAudioAt] while playback has not been reported.
  Duration? get speechToAudioMs =>
      _span(speechEndedAt, firstAudioPlayedAt ?? firstTtsAudioAt);

  /// Total turn duration: speech end → completion.
  Duration? get turnMs => _span(speechEndedAt, completedAt);

  /// Returns a copy with the given fields replaced.
  TurnLatencyRecord copyWith({
    Duration? speechEndedAt,
    Duration? sttFinalAt,
    Duration? llmFirstTokenAt,
    Duration? firstTtsAudioAt,
    Duration? firstAudioPlayedAt,
    Duration? completedAt,
    TurnLatencyStatus? status,
    int? toolRounds,
  }) => TurnLatencyRecord(
    speechEndedAt: speechEndedAt ?? this.speechEndedAt,
    sttFinalAt: sttFinalAt ?? this.sttFinalAt,
    llmFirstTokenAt: llmFirstTokenAt ?? this.llmFirstTokenAt,
    firstTtsAudioAt: firstTtsAudioAt ?? this.firstTtsAudioAt,
    firstAudioPlayedAt: firstAudioPlayedAt ?? this.firstAudioPlayedAt,
    completedAt: completedAt ?? this.completedAt,
    status: status ?? this.status,
    toolRounds: toolRounds ?? this.toolRounds,
  );

  /// One structured log line (`voice_latency …`) for this turn.
  String get logLine =>
      'voice_latency status=${status.name} '
      'speech_to_audio_ms=${_ms(speechToAudioMs)} '
      'stt_ms=${_ms(sttMs)} '
      'llm_ms=${_ms(llmMs)} '
      'tts_ms=${_ms(ttsMs)} '
      'turn_ms=${_ms(turnMs)} '
      'tool_rounds=$toolRounds';

  @override
  String toString() => 'TurnLatencyRecord($logLine)';
}

/// Collects the timestamps of one assistant turn at a time.
final class TurnLatencyTracker {
  /// Creates a tracker; [onTurn] (or [enabled]) decides whether it records.
  TurnLatencyTracker({this.enabled = true, this.onTurn});

  /// When false, every call is a no-op: nothing is recorded or emitted.
  bool enabled;

  /// Optional sink for finished turns (in addition to the return value).
  void Function(TurnLatencyRecord record)? onTurn;

  Duration? _speechEndedAt;
  Duration? _sttFinalAt;
  Duration? _llmFirstTokenAt;
  Duration? _firstTtsAudioAt;
  Duration? _firstAudioPlayedAt;
  int _toolRounds = 0;
  bool _active = false;
  int _turnIndex = 0;

  /// Whether a turn is currently being tracked.
  bool get isTracking => _active;

  /// Number of turns started (also the id of the current turn).
  int get turnIndex => _turnIndex;

  /// Snapshot of the turn in flight, or null when idle/disabled.
  TurnLatencyRecord? get current {
    if (!enabled || !_active) return null;
    return TurnLatencyRecord(
      speechEndedAt: _speechEndedAt,
      sttFinalAt: _sttFinalAt,
      llmFirstTokenAt: _llmFirstTokenAt,
      firstTtsAudioAt: _firstTtsAudioAt,
      firstAudioPlayedAt: _firstAudioPlayedAt,
      toolRounds: _toolRounds,
    );
  }

  /// Starts accounting for a new assistant turn.
  ///
  /// An unfinished previous turn is dropped (hosts that want it accounted call
  /// [endTurn] first).
  void beginTurn({Duration? speechEndedAt}) {
    if (!enabled) return;
    _turnIndex++;
    _active = true;
    _speechEndedAt = speechEndedAt;
    _sttFinalAt = null;
    _llmFirstTokenAt = null;
    _firstTtsAudioAt = null;
    _firstAudioPlayedAt = null;
    _toolRounds = 0;
  }

  /// Records the end of the user's speech.
  void markSpeechEnded(Duration at) {
    if (!enabled || !_active) return;
    _speechEndedAt = at;
  }

  /// Records the arrival of the final STT transcript.
  void markSttFinal(Duration at) {
    if (!enabled || !_active) return;
    _sttFinalAt = at;
  }

  /// Records the first agent token of the turn.
  void markLlmFirstToken(Duration at) {
    if (!enabled || !_active) return;
    _llmFirstTokenAt ??= at;
  }

  /// Records the first synthesized TTS audio chunk.
  void markFirstTtsAudio(Duration at) {
    if (!enabled || !_active) return;
    _firstTtsAudioAt ??= at;
  }

  /// Records the first audio actually played to the user.
  void markFirstAudioPlayed(Duration at) {
    if (!enabled || !_active) return;
    _firstAudioPlayedAt ??= at;
  }

  /// Counts one agent/tool round trip inside the turn.
  void noteToolRound() {
    if (!enabled || !_active) return;
    _toolRounds++;
  }

  /// Closes the turn with [status] at [now] and returns its record.
  ///
  /// Returns null when the tracker is disabled or no turn is in flight.
  TurnLatencyRecord? endTurn(Duration now, TurnLatencyStatus status) {
    if (!enabled || !_active) return null;
    final record = TurnLatencyRecord(
      speechEndedAt: _speechEndedAt,
      sttFinalAt: _sttFinalAt,
      llmFirstTokenAt: _llmFirstTokenAt,
      firstTtsAudioAt: _firstTtsAudioAt,
      firstAudioPlayedAt: _firstAudioPlayedAt,
      completedAt: now,
      status: status,
      toolRounds: _toolRounds,
    );
    _active = false;
    _speechEndedAt = null;
    _sttFinalAt = null;
    _llmFirstTokenAt = null;
    _firstTtsAudioAt = null;
    _firstAudioPlayedAt = null;
    _toolRounds = 0;
    onTurn?.call(record);
    return record;
  }

  /// Drops the turn in flight without producing a record (e.g. a reopened
  /// speculative turn whose work is discarded).
  void reset() {
    _active = false;
    _speechEndedAt = null;
    _sttFinalAt = null;
    _llmFirstTokenAt = null;
    _firstTtsAudioAt = null;
    _firstAudioPlayedAt = null;
    _toolRounds = 0;
  }
}

Duration? _span(Duration? from, Duration? to) {
  if (from == null || to == null) return null;
  return to - from;
}

String _ms(Duration? value) =>
    value == null ? 'n/a' : '${value.inMilliseconds}';
