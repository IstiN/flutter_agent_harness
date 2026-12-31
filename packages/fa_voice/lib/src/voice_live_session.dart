/// Transport-neutral live voice session orchestration.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'false_interruption.dart';
import 'played_truncate.dart';
import 'progressive_transcript.dart';
import 'sentence_chunker.dart';
import 'turn_latency_tracker.dart';
import 'voice_audio.dart';
import 'voice_speech_sanitizer.dart';
import 'voice_transcript_sanitizer.dart';
import 'voice_turn_controller.dart';

/// One PCM16 frame from a microphone / audio edge.
final class VoiceAudioFrame {
  /// Creates a frame at [timestamp].
  const VoiceAudioFrame(this.pcm16, {required this.timestamp});

  /// PCM16 mono 16 kHz payload.
  final Uint8List pcm16;

  /// Frame timestamp on the source's monotonic timeline.
  final Duration timestamp;
}

/// Microphone capture edge.
abstract interface class VoiceAudioSource {
  /// Frames emitted after [start].
  Stream<VoiceAudioFrame> get frames;

  /// Starts capture.
  Future<void> start();

  /// Stops capture and releases the device.
  Future<void> stop();
}

/// Audio playback edge.
abstract interface class VoiceAudioSink {
  /// Plays one PCM16 chunk (implementation may queue).
  Future<void> play(Uint8List pcm16);

  /// Clears all queued/playing audio immediately (barge-in).
  Future<void> clear();
}

/// Optional streaming edge for sinks that keep one live PCM graph: [enqueue]
/// hands a frame over without waiting for it to play, and [drain] resolves
/// once every enqueued frame has finished. The session uses this path when
/// the sink implements it; legacy chunk-at-a-time sinks keep [play].
abstract interface class VoiceStreamingAudioSink implements VoiceAudioSink {
  /// Enqueues one PCM16 frame (returns before it is played).
  Future<void> enqueue(Uint8List pcm16);

  /// Resolves when all frames enqueued so far finished playing.
  Future<void> drain();
}

/// Speech-to-text adapter.
abstract interface class VoiceSttClient {
  /// Transcribes [wav] bytes; [filename] carries the container hint for
  /// turn-based edges (defaults to `utterance.wav`).
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  });
}

/// Streaming text-to-speech adapter.
abstract interface class VoiceTtsClient {
  /// Streams PCM16 audio chunks for [text].
  Stream<Uint8List> synthesize(String text, {String? voice});
}

/// Optional TTS lifecycle capability: release persistent transport
/// resources (e.g. a reused TTS WebSocket) when the live session ends.
abstract interface class VoiceTtsLifecycle {
  /// Closes any transport owned by the TTS client.
  Future<void> close();
}

/// Optional TTS capability: the endpoint accepts one request per assistant
/// turn (streaming audio frames), so the session must send the whole reply
/// text once instead of splitting it into per-sentence requests.
abstract interface class VoiceStreamingTtsClient {
  /// Whether [VoiceLiveSession] should buffer the assistant turn text and
  /// call [VoiceTtsClient.synthesize] once with the entire reply.
  bool get streamsWholeText;
}

/// Optional host capability: merge a continued user utterance into the
/// previous user message and restart the aborted turn (instead of sending a
/// second user message).
abstract interface class VoiceContinuationChatBridge {
  /// Continues the last user message with [text] and restarts the turn.
  void continueUserText(String text);
}

/// Optional TTS capability: assistant text deltas are forwarded to the
/// endpoint while the LLM is still streaming, and one continuous audio
/// stream is returned for the whole turn (AIIN live-text WebSocket).
abstract interface class VoiceLiveTextTtsClient {
  /// Whether [startLiveTurn] is supported by this endpoint.
  bool get streamsLiveText;

  /// Starts one assistant turn fed incrementally via [VoiceTtsTurnStream].
  VoiceTtsTurnStream startLiveTurn({String? voice});
}

/// One assistant turn streamed into a live-text TTS endpoint.
abstract interface class VoiceTtsTurnStream {
  /// Appends a visible assistant text delta.
  void addText(String text);

  /// Marks the assistant text complete (`text.done`).
  void finish();

  /// Audio chunks for the turn (PCM/WAV frames) as they arrive.
  Stream<Uint8List> get audio;

  /// Cancels the turn and closes its audio stream.
  Future<void> cancel();
}

/// Optional host capability: truncate the assistant turn recorded in model
/// history to the audio that was actually played (card C5).
///
/// A barge-in after N ms of playback must not leave the unheard text in the
/// conversation: the model may only read what the user actually heard.
abstract interface class VoiceChatPlayedTruncate {
  /// Replaces the last assistant message's text with [heard] (the prefix
  /// matching the played audio; empty when nothing was heard yet).
  void truncatePlayedAssistant(String heard);
}

/// Optional host capability: abort the active assistant run on barge-in.
abstract interface class VoiceChatInterrupt {
  /// Cancels the in-flight assistant generation/stream.
  void interruptAssistant();
}

/// Optional host capability: send recorded audio straight to the active chat
/// session as an audio message, skipping separate STT.
abstract interface class VoiceAudioChatBridge {
  /// Sends recorded [audioBytes] to the active session without local ASR.
  Future<void> steerUserAudio(
    Uint8List audioBytes, {
    required String filename,
    required String mimeType,
  });
}

/// Bridge into the ONE active chat agent session.
abstract interface class VoiceChatBridge {
  /// Steers a finished user utterance into the active session.
  void steerUserText(String text);

  /// Assistant text deltas from the active session.
  Stream<String> get assistantTextDeltas;

  /// Completes once the active run's assistant text stream ended; the
  /// session flushes any unterminated sentence chunk on it.
  Stream<void> get assistantTurnCompletes;
}

/// Control marker a live-voice assistant emits to end the call. The audio
/// message prompt instructs the model to include it ONLY when the user asks to
/// hang up; the host strips it from visible text/TTS and stops the session.
const String voiceEndCallTag = '[[END_VOICE_CALL]]';

/// Control marker a live-voice assistant emits when a transcript is clearly
/// not addressed to it (background speech, someone talking to another person,
/// an echo of its own speech). The host suppresses the whole reply — no TTS,
/// no error — and returns to listening.
const String voiceIgnoreTag = '[[IGNORE]]';

/// Internal command a live-voice assistant may prefix its reply with to cut
/// the current playback and speak the rest instead of queueing behind it.
const String voiceBreakCommand = '/break';

/// Prompt instruction appended to live-voice user turns so the model knows
/// how to end the call or stay silent on speech meant for someone else.
const String voiceLiveControlInstruction =
    'Voice live call mode. If the user asks to end or hang up the call, '
    'include the exact marker $voiceEndCallTag in your reply and nothing else. '
    'If a transcript is clearly not addressed to you (background speech, '
    'someone talking to another person, an echo of your own previous speech), '
    'reply with exactly $voiceIgnoreTag and nothing else — the host stays '
    'silent and keeps listening.';

/// Live voice session settings.
final class VoiceLiveConfig {
  /// Creates session config.
  const VoiceLiveConfig({
    this.language,
    this.voice,
    this.logger,
    this.minFirstChunkChars = 0,
    this.maxConcurrentTts = 2,
    this.transcriptFilter,
    this.transcriptDecorator,
    this.minInterruptionWords = 0,
    this.maxSuspended = voiceMaxSuspended,
    this.resumeRewind = voiceResumeRewind,
    this.resumeFadeIn = voiceResumeFadeIn,
  });

  /// Optional diagnostics sink (host wiring passes debugPrint; null = silent).
  final void Function(String message)? logger;

  /// Optional STT language hint.
  final String? language;

  /// Optional TTS voice id.
  final String? voice;

  /// Hold a short first sentence until the next one arrives so a greeting
  /// like "Привет!" is not spoken alone before the response's TTS latency
  /// gap. 0 disables the merge.
  final int minFirstChunkChars;

  /// Maximum number of TTS requests in flight at once. Non-streaming TTS
  /// gateways (e.g. AIIN `ain_speech`) contend hard when every sentence is
  /// fired in parallel (observed 29 s first audio for 4 parallel sentences);
  /// capping at 2 overlaps the first two while keeping the first sound
  /// early. Streams still play strictly in order.
  final int maxConcurrentTts;

  /// Optional host filter for recognized STT text (e.g. drop an acoustic
  /// echo of another agent's speech): return an empty string to discard the
  /// utterance before it is steered into the model.
  final String Function(String text)? transcriptFilter;

  /// Optional host decorator for a user transcript sent to the model (e.g.
  /// prepend `[voice interruption]` context when playback was interrupted).
  /// The UI still shows the clean transcript.
  final String Function(String text)? transcriptDecorator;

  /// Minimum number of words in the interrupting transcript that make the
  /// interruption REAL (card knob `minInterruptionWords`, default 2 in the
  /// host). A shorter transcript ("ага", a cough, a filler) is a false
  /// interruption: the suspended reply resumes and the utterance is closed
  /// unanswered. `0` disables the suspension entirely — every barge-in drops
  /// the reply exactly as before (REG).
  final int minInterruptionWords;

  /// How long a suspended reply is held while the interrupting input never
  /// ends (card knob `MAX_SUSPENDED_S`, 30 s). On expiry the reply is dropped.
  final Duration maxSuspended;

  /// Audio replayed from the suspension point on resume (≤ 600 ms), so the
  /// reply restarts on a whole word instead of mid-syllable.
  final Duration resumeRewind;

  /// Fade-in applied to the first resumed samples (10 ms) — a hard step from
  /// silence to the restored waveform is an audible click.
  final Duration resumeFadeIn;
}

/// Maximum time a suspended reply is held while the interrupting input never
/// ends (`MAX_SUSPENDED_S`). On expiry the reply is dropped and the turn is
/// closed.
const Duration voiceMaxSuspended = Duration(seconds: 30);

/// Audio replayed from the suspension point when a reply resumes (≤ 600 ms).
const Duration voiceResumeRewind = Duration(milliseconds: 600);

/// Fade-in applied to the first resumed samples (10 ms).
const Duration voiceResumeFadeIn = Duration(milliseconds: 10);

/// Wall-clock cap of the smart-turn output gate: the reply audio is held no
/// longer than this even when no audio frames advance the controller clock.
const Duration _outputGateCap = Duration(milliseconds: 2000);

/// Retained assistant audio while a reply is suspended: 10 minutes of 16 kHz
/// mono PCM16.
const int voiceSuspendedAudioBytes = 10 * 60 * 16000 * 2;

/// Base class for [VoiceLiveSession] UI events.
sealed class VoiceLiveEvent {
  /// Creates an event.
  const VoiceLiveEvent();
}

/// Turn state changed.
final class VoiceLiveStateEvent extends VoiceLiveEvent {
  /// Creates a state event.
  const VoiceLiveStateEvent(this.state);

  /// New turn state.
  final VoiceTurnState state;
}

/// Speech was confirmed by VAD.
final class VoiceLiveSpeechStartedEvent extends VoiceLiveEvent {
  /// Creates a speech-start event.
  const VoiceLiveSpeechStartedEvent();
}

/// A recognised user utterance.
final class VoiceLiveTranscriptEvent extends VoiceLiveEvent {
  /// Creates a transcript event.
  const VoiceLiveTranscriptEvent(this.text);

  /// Recognised text.
  final String text;
}

/// Assistant text delta from the active agent.
final class VoiceLiveAssistantDeltaEvent extends VoiceLiveEvent {
  /// Creates an assistant-delta event.
  const VoiceLiveAssistantDeltaEvent(this.delta);

  /// Raw streamed text.
  final String delta;
}

/// One assistant utterance actually started playing through the audio sink
/// (the queue may split a reply into several sentences). Hosts use it to
/// attribute spoken agent speech in a multi-agent voice room.
/// A completed assistant text segment (e.g. before a tool call or at the
/// end of a run); the next delta belongs to a new segment.
final class VoiceLiveAssistantTurnCompleteEvent extends VoiceLiveEvent {
  /// Creates the event.
  const VoiceLiveAssistantTurnCompleteEvent();
}

final class VoiceLiveSpokenEvent extends VoiceLiveEvent {
  /// Creates a spoken-utterance event.
  const VoiceLiveSpokenEvent(this.text);

  /// The speakable utterance that started playing.
  final String text;
}

/// Barge-in occurred and playback was cleared.
final class VoiceLiveBargeInEvent extends VoiceLiveEvent {
  /// Creates a barge-in event.
  const VoiceLiveBargeInEvent();
}

/// A barge-in suspended the reply instead of dropping it: generation keeps
/// running, its audio is held back, and the interrupting transcript decides
/// whether the reply resumes ([VoiceLiveReplyResumedEvent]) or is dropped.
final class VoiceLiveReplySuspendedEvent extends VoiceLiveEvent {
  /// Creates a suspension event.
  const VoiceLiveReplySuspendedEvent();
}

/// A suspended reply resumed after a false interruption: the held audio plays
/// on with a short rewind and a fade-in as the rest of the same reply.
final class VoiceLiveReplyResumedEvent extends VoiceLiveEvent {
  /// Creates a resume event.
  const VoiceLiveReplyResumedEvent();
}

/// The reply was dropped after only part of its audio reached the speaker.
///
/// Hosts must truncate the assistant turn recorded in model history to
/// [PlayedAudioTruncation.heard] and describe only
/// [PlayedAudioTruncation.unheard] in the next user message (card C5).
final class VoiceLivePlayedTruncateEvent extends VoiceLiveEvent {
  /// Creates a played-truncation event.
  const VoiceLivePlayedTruncateEvent(this.truncation);

  /// What was heard and what stays unheard of the dropped reply.
  final PlayedAudioTruncation truncation;
}

/// The assistant asked to end the call (control marker in its reply).
final class VoiceLiveEndCallEvent extends VoiceLiveEvent {
  /// Creates an end-call event.
  const VoiceLiveEndCallEvent();
}

/// Per-turn latency accounting: the turn finished (completed, cancelled,
/// failed or incomplete) and the host can read its derived latencies
/// (`speechToAudioMs`, `sttMs`, `llmMs`, `ttsMs`).
final class VoiceTurnLatencyEvent extends VoiceLiveEvent {
  /// Creates a latency event.
  const VoiceTurnLatencyEvent(this.record);

  /// Timestamps and derived latencies of the finished turn.
  final TurnLatencyRecord record;
}

/// A recoverable session failure.
final class VoiceLiveErrorEvent extends VoiceLiveEvent {
  /// Creates an error event.
  const VoiceLiveErrorEvent(this.message);

  /// Human-readable error.
  final String message;
}

/// Orchestrates audio source → turns → STT → agent steering → TTS → sink.
final class VoiceLiveSession {
  /// Creates a live session with injected edges and adapters.
  VoiceLiveSession({
    this.source,
    required this.sink,
    required this.stt,
    required this.tts,
    required this.chat,
    this.config = const VoiceLiveConfig(),
    VoiceTurnController? turnController,
    SentenceChunker? chunker,
  }) : turn = turnController ?? VoiceTurnController(),
       _chunker = chunker ?? SentenceChunker() {
    final rewindBytes =
        (config.resumeRewind.inMilliseconds * voicePcmSampleRate / 1000)
            .round() *
        2;
    _playedRing = PcmRingBuffer(maxBytes: rewindBytes < 2 ? 2 : rewindBytes);
  }

  /// Audio input edge (null for a host-driven turn source that calls
  /// [submitUtterance] with a recorded payload).
  final VoiceAudioSource? source;

  /// Audio output edge.
  final VoiceAudioSink sink;

  /// Speech-to-text adapter.
  final VoiceSttClient stt;

  /// Text-to-speech adapter.
  final VoiceTtsClient tts;

  /// Active-agent steering bridge.
  final VoiceChatBridge chat;

  /// Session configuration.
  final VoiceLiveConfig config;

  /// Turn state machine (exposed for host UI wiring and tests).
  final VoiceTurnController turn;

  final SentenceChunker _chunker;
  final TurnLatencyTracker _latency = TurnLatencyTracker();
  final Stopwatch _latencyClock = Stopwatch()..start();
  final StreamController<VoiceLiveEvent> _events =
      StreamController<VoiceLiveEvent>.broadcast(sync: true);
  final List<VoiceLiveEvent> _emitQueue = [];
  var _emitting = false;
  StreamSubscription<VoiceAudioFrame>? _sourceSub;
  StreamSubscription<String>? _assistantSub;
  StreamSubscription<void>? _assistantDoneSub;
  StreamSubscription<VoiceTurnEvent>? _turnSub;
  final Set<StreamIterator<Uint8List>> _ttsIterators = {};
  Future<void> _speakChain = Future<void>.value();
  var _pendingSpeech = 0;
  var _started = false;
  final Stopwatch _turnWatch = Stopwatch();
  var _sawDelta = false;
  var _segmentSawDelta = false;
  var _assistantSegments = 0;
  var _assistantRunActive = false;
  var _muteAssistantDeltas = false;
  var _speechSeq = 0;
  var _generation = 0;
  var _deltaBuffer = '';
  var _heldFirstChunk = '';
  var _wholeText = '';
  VoiceTtsTurnStream? _liveTurn;
  StringBuffer? _liveTurnText;
  final List<String> _livePending = [];
  var _liveTurnFinished = false;
  var _replyPrefix = '';
  var _replyPrefixDone = false;
  var _breakRequested = false;
  var _breakApplied = false;
  var _currentSpeechText = '';
  DateTime? _speechPlayStartedAt;
  var _speechPlayedMs = 0;
  var _endCallEmitted = false;
  var _ignoreEmitted = false;
  // C2 — false-interruption recovery.
  var _suspended = false;
  var _suspendGeneration = 0;
  Timer? _suspendTimer;
  final PcmRingBuffer _suspendedAudio = PcmRingBuffer(
    maxBytes: voiceSuspendedAudioBytes,
  );
  late final PcmRingBuffer _playedRing;
  final List<_PlayedSegment> _playedSegments = [];
  _PlayedSegment? _currentSegment;
  var _replyText = '';
  Future<void> _resumePlayback = Future<void>.value();
  var _replyFullyPlayed = false;
  PlayedAudioTruncation? _lastPlayedTruncation;
  bool get _wholeTextTts =>
      tts is VoiceStreamingTtsClient &&
      (tts as VoiceStreamingTtsClient).streamsWholeText;
  bool get _liveTextTts =>
      tts is VoiceLiveTextTtsClient &&
      (tts as VoiceLiveTextTtsClient).streamsLiveText;
  var _activeTtsStarts = 0;
  final _ttsStartWaiters = <Completer<void>>[];

  void _resetControlState() {
    _deltaBuffer = '';
    _wholeText = '';
    _segmentSawDelta = false;
    _assistantSegments = 0;
    _cancelLiveTurn();
    _endCallEmitted = false;
    _ignoreEmitted = false;
    _resetReplyCommand();
    // A new user turn starts a new reply: the played-audio ledger of the
    // previous one is finished (its truncation was emitted when it ended).
    _replyText = '';
    _playedSegments.clear();
    _replyFullyPlayed = false;
  }

  void _cancelLiveTurn() {
    final turn = _liveTurn;
    _liveTurn = null;
    _liveTurnFinished = false;
    _liveTurnText = null;
    _livePending.clear();
    if (turn != null) unawaited(turn.cancel());
  }

  void _resetReplyCommand() {
    _replyPrefix = '';
    _replyPrefixDone = false;
    _breakRequested = false;
    _breakApplied = false;
  }

  void _clearPlaybackPosition() {
    _currentSpeechText = '';
    _speechPlayStartedAt = null;
    _speechPlayedMs = 0;
  }

  /// Holds the reply audio while the controller's smart-turn gate is up.
  ///
  /// The gate is only ever raised by an unconfirmed (below threshold) turn-end
  /// score, and it never outlives [SmartTurnConfig.maxWait] from the last
  /// speech frame — the wall clock cap here protects the turn-based edges
  /// where no audio frames arrive to advance the controller's clock.
  Future<void> _awaitOutputGate(int generation) async {
    if (!turn.outputGated) return;
    final started = DateTime.now();
    while (_isActive(generation) &&
        turn.outputGated &&
        DateTime.now().difference(started) < _outputGateCap) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// Whether a reply is currently suspended after a barge-in (generation keeps
  /// running, audio is held back until the interrupting transcript decides).
  bool get replySuspended => _suspended;

  /// The played-audio truncation of the reply dropped by the last interruption
  /// (null when nothing was interrupted yet).
  PlayedAudioTruncation? get lastPlayedTruncation => _lastPlayedTruncation;

  /// Truncation of the reply in flight to the audio that actually played.
  ///
  /// Returns null when the current turn produced no reply text yet. The
  /// speaking rate is measured from the finished utterances of this reply and
  /// falls back to [playedDefaultCharsPerSecond].
  PlayedAudioTruncation? get playedTruncation {
    final playedMs = playedAudioMs;
    final segments = _playedSegments
        .map((segment) => segment.text.trim())
        .where((text) => text.isNotEmpty)
        .toList();
    final sent = _replyText.trim().isNotEmpty
        ? _replyText.trim()
        : segments.join(' ');
    if (sent.isEmpty) return null;
    if (_replyFullyPlayed) {
      // The whole reply played to the end: it is never truncated (C5).
      final heard = sent.trimRight();
      return PlayedAudioTruncation(
        sent: sent,
        heard: heard,
        unheard: '',
        playedMs: playedMs,
      );
    }
    return truncateAssistantToPlayed(
      sent,
      playedMs: playedMs,
      charsPerSecond: _measuredCharsPerSecond(),
    );
  }

  /// Milliseconds of the current reply's audio that reached the speaker.
  int get playedAudioMs {
    final inFlight = _speechPlayStartedAt == null
        ? 0
        : DateTime.now().difference(_speechPlayStartedAt!).inMilliseconds;
    var total = inFlight;
    for (final segment in _playedSegments) {
      total += segment.playedMs;
    }
    return total;
  }

  int _measuredCharsPerSecond() {
    var chars = 0;
    var ms = 0;
    for (final segment in _playedSegments) {
      if (segment.playedMs <= 0) continue;
      chars += segment.text.trim().length;
      ms += segment.playedMs;
    }
    if (ms <= 0 || chars <= 0) return playedDefaultCharsPerSecond;
    return (chars * 1000 / ms).round().clamp(6, 40);
  }

  /// Freezes the playback clock of the in-flight utterance (suspension stops
  /// playback, so the reported position must stop advancing too).
  void _freezePlaybackPosition() {
    final startedAt = _speechPlayStartedAt;
    if (startedAt == null) return;
    _addPlayedMs(DateTime.now().difference(startedAt).inMilliseconds);
    _speechPlayStartedAt = null;
  }

  /// Counts [ms] of played audio on both the display counter and the
  /// played-audio ledger of the current utterance.
  void _addPlayedMs(int ms) {
    if (ms <= 0) return;
    _speechPlayedMs += ms;
    _currentSegment?.playedMs += ms;
  }

  /// Publishes the played-audio truncation of a dropped reply (C5) and
  /// remembers it for hosts that read it after the fact.
  void _emitPlayedTruncation(PlayedAudioTruncation? truncation) {
    if (truncation == null) return;
    _lastPlayedTruncation = truncation;
    _log(
      'played truncate played_ms=${truncation.playedMs} '
      'heard_chars=${truncation.heard.length} '
      'unheard_chars=${truncation.unheard.length}',
    );
    _emit(VoiceLivePlayedTruncateEvent(truncation));
  }

  /// Whether a barge-in must suspend the reply instead of dropping it.
  ///
  /// Requires the recovery to be enabled ([VoiceLiveConfig.minInterruptionWords]
  /// > 0) and something actually playing (edge case E2): interrupting silence
  /// is an ordinary turn.
  bool get _canSuspend =>
      config.minInterruptionWords > 0 && !_suspended && _pendingSpeech > 0;

  /// Suspends the reply on a barge-in: generation keeps running, its audio is
  /// held in [_suspendedAudio] instead of reaching the sink, and the
  /// interrupting transcript decides what happens next.
  void _suspendReply() {
    _freezePlaybackPosition();
    _suspended = true;
    _suspendGeneration = _generation;
    _suspendedAudio.clear();
    _suspendTimer?.cancel();
    _suspendTimer = Timer(
      config.maxSuspended,
      () => _expireSuspend(_suspendGeneration),
    );
    _log(
      'reply suspended on barge-in '
      '(max_suspended_s=${config.maxSuspended.inSeconds})',
    );
    _emit(const VoiceLiveReplySuspendedEvent());
    unawaited(sink.clear());
  }

  /// `MAX_SUSPENDED_S` expired: input that never ends cannot hold the reply
  /// forever — drop it and close the turn (edge case E3).
  void _expireSuspend(int generation) {
    if (!_suspended || generation != _suspendGeneration) return;
    _log(
      'suspended reply expired after ${config.maxSuspended.inSeconds}s — '
      'dropping',
    );
    _dropSuspendedReply();
    // E3 — the stuck suspension closes the turn: the mic listens again.
    turn.startListening();
  }

  /// Drops the suspended reply exactly like the pre-recovery barge-in, and
  /// publishes what was actually heard (C5).
  void _dropSuspendedReply() {
    final truncation = playedTruncation;
    _suspendTimer?.cancel();
    _suspendTimer = null;
    _suspended = false;
    _suspendedAudio.clear();
    _playedRing.clear();
    _generation++;
    _pendingSpeech = 0;
    _chunker.clear();
    _heldFirstChunk = '';
    _wholeText = '';
    _resetControlState();
    _speakChain = Future<void>.value();
    _clearPlaybackPosition();
    _muteAssistantDeltas = true;
    _interruptAssistant();
    unawaited(_cancelTts());
    unawaited(sink.clear());
    _emitPlayedTruncation(truncation);
  }

  /// Resumes a suspended reply after a false interruption: the last
  /// [VoiceLiveConfig.resumeRewind] of played audio replays with a
  /// [VoiceLiveConfig.resumeFadeIn] ramp, then the held audio continues as the
  /// rest of the same reply.
  void _resumeSuspended({required int words}) {
    if (!_suspended) return;
    _suspendTimer?.cancel();
    _suspendTimer = null;
    _suspended = false;
    final buffered = _suspendedAudio.toBytes();
    _suspendedAudio.clear();
    final rewind = applyFadeIn(
      tailPcm16(
        _playedRing.toBytes(),
        ms: config.resumeRewind.inMilliseconds,
      ),
      ms: config.resumeFadeIn.inMilliseconds,
    );
    _playedRing.clear();
    _muteAssistantDeltas = false;
    _speechPlayStartedAt = DateTime.now();
    _log(
      'false interruption ($words word(s)) — resuming reply '
      'rewind_bytes=${rewind.length} held_bytes=${buffered.length}',
    );
    // The rewind + held audio play first; chunks the still-running generation
    // produces are serialized behind them through [_resumePlayback].
    _resumePlayback = _playResumedAudio(rewind, buffered);
    _emit(const VoiceLiveReplyResumedEvent());
    turn.markSpeaking();
  }

  /// Bytes per resumed-audio replay slice (100 ms of 16 kHz PCM16).
  static const int _resumeSliceBytes = 3200;

  Future<void> _playResumedAudio(Uint8List rewind, Uint8List buffered) async {
    try {
      if (rewind.isNotEmpty) await _playRaw(rewind);
      if (buffered.isEmpty) return;
      if (_suspended) {
        // Barge-in again before the held audio played: keep it for the next
        // resume (ahead of anything produced since) and stay suspended.
        _suspendedAudio.prepend(buffered);
        return;
      }
      // Replay the held audio in slices: a barge-in landing mid-replay keeps
      // the un-played tail (otherwise a middle section of the reply is lost).
      for (
        var offset = 0;
        offset < buffered.length;
        offset += _resumeSliceBytes
      ) {
        if (_suspended) {
          _suspendedAudio.prepend(Uint8List.sublistView(buffered, offset));
          return;
        }
        final end = math.min(offset + _resumeSliceBytes, buffered.length);
        await _playRaw(Uint8List.sublistView(buffered, offset, end));
      }
    } on Object catch (error) {
      _log('resume playback failed: $error');
    }
  }

  Future<void> _playRaw(Uint8List pcm16) async {
    final streamingSink = sink is VoiceStreamingAudioSink
        ? sink as VoiceStreamingAudioSink
        : null;
    if (streamingSink != null) {
      await streamingSink.enqueue(pcm16);
      await streamingSink.drain();
      return;
    }
    await sink.play(pcm16);
  }

  /// Applies the false-interruption rule to a finished interrupting utterance.
  ///
  /// Returns true when the utterance was consumed by the recovery path (the
  /// reply resumed, or the utterance was closed unanswered) and must NOT be
  /// sent to the model.
  bool _handleInterruption(String text) {
    final decision = decideInterruption(
      suspended: _suspended,
      transcript: text,
      minInterruptionWords: config.minInterruptionWords,
    );
    switch (decision) {
      case InterruptionDecision.none:
        return false;
      case InterruptionDecision.falseInterruption:
        _resumeSuspended(words: countSpokenWords(text));
        return true;
      case InterruptionDecision.realInterruption:
        _log('real interruption — dropping the suspended reply');
        _dropSuspendedReply();
        return false;
    }
  }

  /// Registers a new playable utterance of the current reply: owns the text
  /// shown as being spoken and the played-audio ledger entry that measures
  /// this reply's speaking rate.
  void _beginPlayedSegment(String text) {
    _currentSegment = _PlayedSegment(text);
    _playedSegments.add(_currentSegment!);
    _speechPlayedMs = 0;
    if (_suspended) {
      _speechPlayStartedAt = null;
      return;
    }
    turn.markSpeaking();
    _currentSpeechText = text;
    _emit(VoiceLiveSpokenEvent(text));
    _speechPlayStartedAt = DateTime.now();
    _latency.markFirstAudioPlayed(_latencyClock.elapsed);
  }

  /// Plays one TTS chunk, or holds it while the reply is suspended.
  ///
  /// Returns true when the chunk actually went to the sink (so the caller can
  /// count it as played audio).
  Future<bool> _playChunkTo(Uint8List chunk, int generation) async {
    if (_suspended && generation == _suspendGeneration) {
      _suspendedAudio.add(chunk);
      return false;
    }
    // A resumed reply replays its rewind + held audio before new chunks.
    // The state is re-validated after every await: a second barge-in during
    // the resume suspends the reply again (the chunk must be held, not played
    // over the user's speech), and a dropped reply invalidates the generation.
    while (true) {
      final pending = _resumePlayback;
      await pending;
      if (generation != _generation) return false;
      if (_suspended && generation == _suspendGeneration) {
        _suspendedAudio.add(chunk);
        return false;
      }
      // A newer resume replaced the future we waited on → wait for it too.
      if (identical(pending, _resumePlayback)) break;
    }
    _playedRing.add(chunk);
    final streamingSink = sink is VoiceStreamingAudioSink
        ? sink as VoiceStreamingAudioSink
        : null;
    if (streamingSink != null) {
      await streamingSink.enqueue(chunk);
      return true;
    }
    await sink.play(chunk);
    return true;
  }

  /// Human/model-readable snapshot of what is being spoken right now: whether
  /// TTS is active, elapsed ms of the current utterance, and its text. The
  /// voice subagent receives this before each turn so it can decide whether
  /// to cut in with [`voiceBreakCommand`] or queue behind the current speech.
  String playbackStatus() {
    final speaking =
        _pendingSpeech > 0 || turn.state == VoiceTurnState.speaking;
    if (!speaking) return 'idle — nothing is being spoken';
    final elapsedMs =
        _speechPlayedMs +
        (_speechPlayStartedAt == null
            ? 0
            : DateTime.now().difference(_speechPlayStartedAt!).inMilliseconds);
    final flat = _currentSpeechText.replaceAll(RegExp(r'\s+'), ' ').trim();
    final shown = flat.length > 500 ? '${flat.substring(0, 499)}…' : flat;
    return 'speaking=true; elapsed_ms=$elapsedMs; '
        'pending_segments=$_pendingSpeech; current_text="$shown"';
  }

  /// Broadcast stream of session events.
  Stream<VoiceLiveEvent> get events => _events.stream;

  /// Progressive split of the interim (partial) STT transcript: [fixedText]
  /// never rewrites, [activeText] is the tail; [ProgressiveTranscript.text] is
  /// what the UI should show while the user is still speaking.
  final ProgressiveTranscript partialTranscript = ProgressiveTranscript();

  /// Whether the session is running.
  bool get isRunning => _started;

  /// Starts capture, turn processing and assistant consumption.
  void _log(String message) => config.logger?.call('[voice] $message');

  /// Starts latency accounting for a new turn; a no-op when disabled.
  void _latencyBegin({Duration? speechEndedAt}) {
    _latency.enabled = _events.hasListener || config.logger != null;
    _latency.beginTurn(speechEndedAt: speechEndedAt);
  }

  /// Closes the latency turn and surfaces it as [VoiceTurnLatencyEvent] plus
  /// one structured `voice_latency …` log line.
  void _latencyEnd(TurnLatencyStatus status) {
    _latency.enabled = _events.hasListener || config.logger != null;
    final record = _latency.endTurn(_latencyClock.elapsed, status);
    if (record == null) return;
    _emit(VoiceTurnLatencyEvent(record));
    _log(record.logLine);
  }

  /// Completes the latency turn once the reply audio drained and the assistant
  /// run that produced it finished; a later tool round belongs to the same
  /// turn while it is still tracked.
  void _maybeCompleteLatency() {
    if (_pendingSpeech != 0 || _assistantRunActive) return;
    _latencyEnd(TurnLatencyStatus.completed);
  }

  Future<void> start() async {
    if (_started) return;
    _started = true;
    _log('session start');
    _generation++;
    turn.addCancelListener(_onBargeInCancel);
    _turnSub = turn.events.listen(_onTurnEvent);
    final input = source;
    if (input != null) {
      _sourceSub = input.frames.listen((frame) {
        turn.feedAudio(frame.pcm16, timestamp: frame.timestamp);
      });
    }
    _assistantSub = chat.assistantTextDeltas.listen(_onAssistantDelta);
    _assistantDoneSub = chat.assistantTurnCompletes.listen(
      (_) => _flushPendingSpeech(),
    );
    turn.startListening();
    if (input != null) await input.start();
  }

  /// Submits an already-recorded utterance (host turn-based audio edge).
  ///
  /// Used by platforms whose microphone edge records a complete file
  /// instead of streaming PCM; the STT adapter receives [filename] as the
  /// container hint. The same steering/TTS pipeline runs as a VAD turn.
  Future<void> submitUtterance(
    Uint8List audioBytes, {
    String filename = 'utterance.wav',
  }) async {
    if (!_started || audioBytes.isEmpty) return;
    turn.markThinking();
    _latencyBegin(speechEndedAt: _latencyClock.elapsed);
    await _transcribeAndSteer(audioBytes, _generation, filename: filename);
  }

  /// Submits an already-recorded utterance as an AUDIO message, bypassing
  /// STT: the chat bridge must implement [VoiceAudioChatBridge]. Used when
  /// the transcription slot is configured "same as main connection" and the
  /// main chat model understands audio input directly.
  Future<void> submitAudioUtterance(
    Uint8List audioBytes, {
    required String filename,
    required String mimeType,
  }) async {
    if (!_started || audioBytes.isEmpty) return;
    final bridge = chat;
    if (bridge is! VoiceAudioChatBridge) {
      _emit(
        const VoiceLiveErrorEvent(
          'Direct audio input is not supported by this chat bridge.',
        ),
      );
      turn.startListening();
      return;
    }
    final audioBridge = bridge as VoiceAudioChatBridge;
    turn.markThinking();
    _resetControlState();
    _latencyBegin(speechEndedAt: _latencyClock.elapsed);
    _latency.markSttFinal(_latencyClock.elapsed);
    _turnWatch
      ..reset()
      ..start();
    _sawDelta = false;
    _muteAssistantDeltas = false;
    _log(
      'audio steer bytes=${audioBytes.length} file=$filename mime=$mimeType',
    );
    try {
      await audioBridge.steerUserAudio(
        audioBytes,
        filename: filename,
        mimeType: mimeType,
      );
    } on Object catch (error) {
      if (!_started) return;
      _emit(VoiceLiveErrorEvent('Audio send failed: $error'));
      turn.startListening();
    }
  }

  /// Stops any active TTS/queued speech and returns the turn to listening
  /// (used by turn-based edges for a push-to-talk barge-in).
  void interrupt() {
    if (!_started) return;
    _log('interrupt');
    if (_canSuspend) {
      // False-interruption recovery: hold the reply instead of dropping it;
      // the interrupting transcript decides (C2).
      _suspendReply();
      turn.startListening();
      return;
    }
    final truncation = playedTruncation;
    _latencyEnd(TurnLatencyStatus.cancelled);
    _generation++;
    _pendingSpeech = 0;
    _chunker.clear();
    _heldFirstChunk = '';
    _speakChain = Future<void>.value();
    _clearPlaybackPosition();
    _resetReplyCommand();
    _muteAssistantDeltas = true;
    _interruptAssistant();
    unawaited(_cancelTts());
    unawaited(sink.clear());
    _emitPlayedTruncation(truncation);
    turn.startListening();
  }

  /// Stops the session and cancels all active audio work.
  Future<void> stop() async {
    if (!_started) return;
    _latencyEnd(TurnLatencyStatus.cancelled);
    _started = false;
    _generation++;
    turn.removeCancelListener(_onBargeInCancel);
    final input = source;
    if (input != null) await input.stop();
    await _sourceSub?.cancel();
    await _assistantSub?.cancel();
    await _assistantDoneSub?.cancel();
    await _turnSub?.cancel();
    _sourceSub = null;
    _assistantSub = null;
    _assistantDoneSub = null;
    _turnSub = null;
    _resetControlState();
    _heldFirstChunk = '';
    _clearPlaybackPosition();
    _suspendTimer?.cancel();
    _suspendTimer = null;
    _suspended = false;
    _suspendedAudio.clear();
    _playedRing.clear();
    _currentSegment = null;
    await _cancelTts();
    turn.stop();
    await sink.clear();
    _log('session stop');
  }

  void _onTurnEvent(VoiceTurnEvent event) {
    switch (event) {
      case VoiceStateChangedEvent(:final state):
        _emit(VoiceLiveStateEvent(state));
      case VoicePhaseChangedEvent():
        break;
      case VoiceTurnReopenedEvent():
        _onTurnReopened();
      case VoiceSpeechStartedEvent():
        _emit(const VoiceLiveSpeechStartedEvent());
      case VoiceUtteranceReadyEvent(:final wavBytes):
        _latencyBegin(speechEndedAt: _latencyClock.elapsed);
        final generation = _generation;
        unawaited(_transcribeAndSteer(wavBytes, generation));
      case VoiceBargeInEvent():
        _emit(const VoiceLiveBargeInEvent());
      case VoiceClearAudioBufferEvent():
        break;
    }
  }

  /// Resumed speech reopened the speculative soft-end: the turn continues, so
  /// every speculative STT/LLM/TTS result of the closed guess is dropped
  /// before it reaches the audio sink.
  void _onTurnReopened() {
    _log('turn reopened: discarding speculative work');
    _latency.reset();
    _generation++;
    _pendingSpeech = 0;
    _chunker.clear();
    _heldFirstChunk = '';
    _speakChain = Future<void>.value();
    _clearPlaybackPosition();
    _resetControlState();
    partialTranscript.reset();
    _muteAssistantDeltas = true;
    unawaited(_cancelTts());
    unawaited(sink.clear());
  }

  /// Updates the live partial transcript used by the end-of-turn heuristic
  /// (so the extended-silence window engages on unfinished phrases).
  ///
  /// The progressive split ([partialTranscript]) keeps a frozen prefix that is
  /// never rewritten, so the UI can render [ProgressiveTranscript.text] while
  /// the user is still speaking.
  String updatePartialTranscript(String text) {
    if (!_started) return partialTranscript.text;
    final split = partialTranscript.update(
      text,
      timestamp: _latencyClock.elapsed,
    );
    turn.updatePartialTranscript(split);
    return split;
  }

  /// Submits an already-transcribed user utterance (used by the live
  /// streaming-STT edge while the user is still finishing the phrase).
  Future<void> submitTranscript(String raw, {bool userUtterance = true}) async {
    if (!_started) return;
    turn.markThinking();
    _latencyBegin(speechEndedAt: _latencyClock.elapsed);
    final generation = _generation;
    final text = sanitizeVoiceTranscript(raw);
    _log('stt transcript rawLen=${raw.length} textLen=${text.length}');
    if (!_isActive(generation)) return;
    if (text.isEmpty) {
      _emit(const VoiceLiveTranscriptEvent(''));
      turn.startListening();
      return;
    }
    // False-interruption recovery: a 1-2 word "interruption" resumes the
    // suspended reply and never reaches the model (C2).
    if (userUtterance && _handleInterruption(text)) return;
    _latency.markSttFinal(_latencyClock.elapsed);
    final payload = userUtterance
        ? (config.transcriptDecorator?.call(text) ?? text)
        : text;
    _emit(VoiceLiveTranscriptEvent(text));
    partialTranscript.reset();
    _resetControlState();
    _turnWatch
      ..reset()
      ..start();
    _sawDelta = false;
    _log('steer text="$payload"');
    _muteAssistantDeltas = false;
    chat.steerUserText(payload);
  }

  /// Submits a continuation of the last user utterance: the host merges it
  /// into that user message and restarts the previous (aborted) request.
  Future<void> continueTranscript(String raw) async {
    if (!_started) return;
    turn.markThinking();
    _latencyBegin(speechEndedAt: _latencyClock.elapsed);
    final generation = _generation;
    final text = sanitizeVoiceTranscript(raw);
    _log('continue transcript rawLen=${raw.length} textLen=${text.length}');
    if (!_isActive(generation)) return;
    if (text.isEmpty) {
      _emit(const VoiceLiveTranscriptEvent(''));
      turn.startListening();
      return;
    }
    if (_handleInterruption(text)) return;
    _latency.markSttFinal(_latencyClock.elapsed);
    final payload = config.transcriptDecorator?.call(text) ?? text;
    _emit(VoiceLiveTranscriptEvent(text));
    partialTranscript.reset();
    _resetControlState();
    _turnWatch
      ..reset()
      ..start();
    _sawDelta = false;
    _log('continue text="$payload"');
    _muteAssistantDeltas = false;
    final bridge = chat;
    if (bridge is VoiceContinuationChatBridge) {
      (bridge as VoiceContinuationChatBridge).continueUserText(payload);
    } else {
      chat.steerUserText(payload);
    }
  }

  Future<void> _transcribeAndSteer(
    Uint8List wav,
    int generation, {
    String? filename,
  }) async {
    final sttWatch = Stopwatch()..start();
    _log('stt start bytes=${wav.length}');
    try {
      final raw = await stt.transcribe(
        wav,
        language: config.language,
        filename: filename,
      );
      _latency.markSttFinal(_latencyClock.elapsed);
      final rawText = sanitizeVoiceTranscript(raw);
      final text = config.transcriptFilter?.call(rawText) ?? rawText;
      if (!_isActive(generation)) {
        // Barge-in/stop invalidated this STT request while it was in
        // flight. Never drop a non-empty transcription silently: surface
        // it in the transcript so the host/UI can show what was heard.
        if (text.isNotEmpty) _emit(VoiceLiveTranscriptEvent(text));
        return;
      }
      _log('stt done ms=${sttWatch.elapsedMilliseconds} rawLen=${raw.length}');
      if (text.isEmpty) {
        _emit(const VoiceLiveTranscriptEvent(''));
        turn.startListening();
        return;
      }
      if (_handleInterruption(text)) return;
      final payload = config.transcriptDecorator?.call(text) ?? text;
      _emit(VoiceLiveTranscriptEvent(text));
      partialTranscript.reset();
      _resetControlState();
      _turnWatch
        ..reset()
        ..start();
      _sawDelta = false;
      _log('steer text="$payload"');
      _muteAssistantDeltas = false;
      chat.steerUserText(payload);
    } on Object catch (error) {
      if (!_isActive(generation)) return;
      _latencyEnd(TurnLatencyStatus.failed);
      _emit(VoiceLiveErrorEvent('STT failed: $error'));
      turn.startListening();
    }
  }

  /// Removes the end-call and ignore markers from streamed assistant text
  /// (even when split across deltas) and emits [VoiceLiveEndCallEvent] once.
  /// An ignore marker suppresses the whole reply silently.
  String _filterAssistantDelta(String delta) {
    _deltaBuffer += delta;
    final out = StringBuffer();
    while (true) {
      final endIndex = _deltaBuffer.indexOf(voiceEndCallTag);
      final ignoreIndex = _deltaBuffer.indexOf(voiceIgnoreTag);
      String? matched;
      var index = -1;
      if (endIndex >= 0 && (ignoreIndex < 0 || endIndex < ignoreIndex)) {
        matched = voiceEndCallTag;
        index = endIndex;
      } else if (ignoreIndex >= 0) {
        matched = voiceIgnoreTag;
        index = ignoreIndex;
      }
      if (matched != null) {
        if (matched == voiceIgnoreTag) {
          _deltaBuffer = '';
          _ignoreEmitted = true;
          _muteAssistantDeltas = true;
          return '';
        }
        out.write(_deltaBuffer.substring(0, index));
        _deltaBuffer = _deltaBuffer.substring(index + matched.length);
        if (!_endCallEmitted) {
          _endCallEmitted = true;
          _emit(const VoiceLiveEndCallEvent());
        }
        continue;
      }
      var hold = 0;
      final maxTag = math.max(voiceEndCallTag.length, voiceIgnoreTag.length);
      final maxHold = math.min(_deltaBuffer.length, maxTag - 1);
      for (var n = maxHold; n > 0; n--) {
        final suffix = _deltaBuffer.substring(_deltaBuffer.length - n);
        if (voiceEndCallTag.startsWith(suffix) ||
            voiceIgnoreTag.startsWith(suffix)) {
          hold = n;
          break;
        }
      }
      out.write(
        hold == 0
            ? _deltaBuffer
            : _deltaBuffer.substring(0, _deltaBuffer.length - hold),
      );
      _deltaBuffer = hold == 0
          ? ''
          : _deltaBuffer.substring(_deltaBuffer.length - hold);
      break;
    }
    return out.toString();
  }

  void _onAssistantDelta(String delta) {
    if (!_started || delta.isEmpty || _muteAssistantDeltas) return;
    final visible = _filterAssistantDelta(delta);
    if (visible.isEmpty) return;
    if (!_sawDelta) {
      _sawDelta = true;
      _latency.markLlmFirstToken(_latencyClock.elapsed);
      _log(
        'assistant first delta after steer '
        'ms=${_turnWatch.elapsedMilliseconds} chars=${visible.length}',
      );
    }
    _assistantRunActive = true;
    if (!_segmentSawDelta) {
      _segmentSawDelta = true;
      // A second/third assistant segment inside the same turn means the agent
      // ran a tool round trip; only the first segment is the first token.
      if (_assistantSegments > 0) _latency.noteToolRound();
      _assistantSegments++;
    }
    final speakable = _filterReplyCommand(visible);
    _handleVisible(speakable);
  }

  void _handleVisible(String visible) {
    if (visible.isEmpty) return;
    // The model's own text of this reply: the base for the played-audio
    // truncation (the TTS chunks are sanitized copies of it).
    _replyText += visible;
    _emit(VoiceLiveAssistantDeltaEvent(visible));
    if (_liveTextTts) {
      _feedLiveVisible(visible);
      return;
    }
    if (_wholeTextTts) {
      _wholeText += visible;
      return;
    }
    final chunks = _chunker.add(visible);
    for (final chunk in chunks) {
      _enqueueOrHoldFirst(chunk);
    }
  }

  String _sanitizeLiveDelta(String raw) {
    if (raw.isEmpty) return '';
    var text = raw
        .replaceAll('**', '')
        .replaceAll('__', '')
        .replaceAll('~~', '')
        .replaceAll('`', '');
    text = text.replaceAll(RegExp(r'\s*\n+\s*'), ', ');
    text = text.replaceAll(RegExp(r'[ \t]+'), ' ');
    if (text.trim().isEmpty) return '';
    return text;
  }

  void _feedLiveVisible(String visible) {
    final cleaned = _sanitizeLiveDelta(visible);
    if (cleaned.isEmpty) return;
    if (_liveTurnFinished) return;
    var turn = _liveTurn;
    if (turn == null) {
      final client = tts as VoiceLiveTextTtsClient;
      turn = client.startLiveTurn(voice: config.voice);
      _liveTurn = turn;
      final buffer = StringBuffer();
      _liveTurnText = buffer;
      _enqueueLiveTurn(turn, buffer);
      for (final pending in _livePending) {
        buffer.write(pending);
        turn.addText(pending);
      }
      _livePending.clear();
    }
    if (_liveTurnFinished) return;
    _liveTurnText?.write(cleaned);
    turn.addText(cleaned);
  }

  void _enqueueLiveTurn(VoiceTtsTurnStream liveTurn, StringBuffer liveText) {
    final generation = _generation;
    final seq = ++_speechSeq;
    final enqueuedAt = DateTime.now();
    _log('tts live enqueue #$seq');
    final iterator = StreamIterator<Uint8List>(liveTurn.audio);
    _ttsIterators.add(iterator);
    final firstChunk = _acquireTtsStart().then((_) async {
      try {
        return await _nextChunk(iterator);
      } finally {
        _releaseTtsStart();
      }
    });
    _pendingSpeech++;
    _speakChain = _speakChain.then((_) async {
      try {
        if (!_isActive(generation)) return;
        final first = await firstChunk;
        final firstMs = DateTime.now().difference(enqueuedAt).inMilliseconds;
        if (!_isActive(generation)) return;
        if (first is! bool) {
          _emitTtsError(generation, first);
          return;
        }
        if (!first) {
          _log('tts live empty #$seq after_ms=$firstMs');
          return;
        }
        final playbackGate = await _beginPlaybackTurn();
        if (!_isActive(generation)) {
          if (!playbackGate.isCompleted) playbackGate.complete();
          return;
        }
        try {
          final text = liveText.toString().trim();
          _log('tts live first chunk #$seq after_ms=$firstMs');
          _latency.markFirstTtsAudio(_latencyClock.elapsed);
          await _awaitOutputGate(generation);
          if (!_isActive(generation)) return;
          _beginPlayedSegment(text.isEmpty ? '…' : text);
          final playStarted = DateTime.now();
          _log(
            'play start #$seq queue_wait_ms='
            '${playStarted.difference(enqueuedAt).inMilliseconds}',
          );
          final streamingSink = sink is VoiceStreamingAudioSink
              ? sink as VoiceStreamingAudioSink
              : null;
          if (streamingSink != null) {
            final playedFirst = await _playChunkTo(iterator.current, generation);
            while (true) {
              final next = await _nextChunk(iterator);
              if (!_isActive(generation)) break;
              if (next is! bool) {
                _emitTtsError(generation, next);
                break;
              }
              if (!next) break;
              await _playChunkTo(iterator.current, generation);
            }
            await streamingSink.drain();
            if (_speechPlayStartedAt != null) {
              _addPlayedMs(
                DateTime.now().difference(_speechPlayStartedAt!).inMilliseconds,
              );
              _speechPlayStartedAt = null;
            }
            _log(
              'play done #$seq ms='
              '${DateTime.now().difference(playStarted).inMilliseconds} '
              'streamed=${playedFirst || _pendingSpeech > 0}',
            );
          } else {
            final chunkWatch = Stopwatch()..start();
            final playedFirst = await _playChunkTo(iterator.current, generation);
            if (playedFirst) {
              _addPlayedMs(chunkWatch.elapsedMilliseconds);
              _speechPlayStartedAt = null;
            }
            _log(
              'play done #$seq ms='
              '${DateTime.now().difference(playStarted).inMilliseconds}',
            );
            while (true) {
              final next = await _nextChunk(iterator);
              if (!_isActive(generation)) break;
              if (next is! bool) {
                _emitTtsError(generation, next);
                break;
              }
              if (!next) break;
              chunkWatch.reset();
              _speechPlayStartedAt = DateTime.now();
              final played = await _playChunkTo(iterator.current, generation);
              if (played) {
                _addPlayedMs(chunkWatch.elapsedMilliseconds);
                _speechPlayStartedAt = null;
              } else {
                _speechPlayStartedAt = null;
              }
            }
          }
        } finally {
          if (identical(_activePlaybackGate, playbackGate)) {
            _activePlaybackGate = null;
          }
          if (!playbackGate.isCompleted) playbackGate.complete();
        }
      } on Object catch (error) {
        _emitTtsError(generation, error);
      } finally {
        _ttsIterators.remove(iterator);
        await iterator.cancel();
        if (_isActive(generation)) {
          if (_pendingSpeech > 0) _pendingSpeech--;
          // A suspended reply is not finished: its held audio still plays on
          // resume (C2), so the turn stays open.
          if (_pendingSpeech == 0 && !_suspended) {
            _replyFullyPlayed = true;
            _clearPlaybackPosition();
            _maybeCompleteLatency();
            turn.startListening();
          }
        }
      }
    });
  }

  /// Consumes a leading [`voiceBreakCommand`] from the assistant reply (it
  /// may be split across deltas), strips it from visible text, and applies
  /// the playback cut once. Returns the speakable remainder.
  String _filterReplyCommand(String visible) {
    if (_replyPrefixDone) return visible;
    _replyPrefix += visible;
    final trimmed = _replyPrefix.trimLeft();
    if (trimmed.startsWith(voiceBreakCommand)) {
      final rest = trimmed
          .substring(voiceBreakCommand.length)
          .replaceFirst(RegExp(r'^\s+'), '');
      _replyPrefix = '';
      _replyPrefixDone = true;
      _applyBreakCommand();
      return rest;
    }
    if (voiceBreakCommand.startsWith(trimmed)) return '';
    final out = _replyPrefix;
    _replyPrefix = '';
    _replyPrefixDone = true;
    return out;
  }

  void _flushReplyPrefix() {
    if (_replyPrefixDone) return;
    final held = _replyPrefix;
    _replyPrefix = '';
    _replyPrefixDone = true;
    if (held.trim() == voiceBreakCommand) {
      _applyBreakCommand();
      return;
    }
    if (held.isNotEmpty) _handleVisible(held);
  }

  void _applyBreakCommand() {
    _breakRequested = true;
    if (_breakApplied) return;
    _breakApplied = true;
    _log('break command: interrupting current playback');
    _breakPlayback();
  }

  void _breakPlayback() {
    _generation++;
    _pendingSpeech = 0;
    _chunker.clear();
    _heldFirstChunk = '';
    _wholeText = '';
    final live = _liveTurn;
    _liveTurn = null;
    _liveTurnFinished = false;
    _liveTurnText = null;
    _livePending.clear();
    if (live != null) unawaited(live.cancel());
    _speakChain = Future<void>.value();
    _clearPlaybackPosition();
    unawaited(_cancelTts());
    unawaited(sink.clear());
  }

  void _enqueueOrHoldFirst(String chunk) {
    if (_heldFirstChunk.isNotEmpty) {
      final combined = '$_heldFirstChunk $chunk';
      _heldFirstChunk = '';
      _enqueueSpeech(combined);
      return;
    }
    if (_speechSeq == 0 &&
        config.minFirstChunkChars > 0 &&
        chunk.length < config.minFirstChunkChars &&
        (chunk.contains('!') || chunk.contains('?'))) {
      _heldFirstChunk = chunk;
      return;
    }
    _enqueueSpeech(chunk);
  }

  void _flushPendingSpeech() {
    if (_deltaBuffer.isNotEmpty) {
      final tail = _deltaBuffer;
      _deltaBuffer = '';
      if (!voiceEndCallTag.startsWith(tail) &&
          !voiceIgnoreTag.startsWith(tail)) {
        _handleVisible(_filterReplyCommand(tail));
      }
    }
    _flushReplyPrefix();
    if (_liveTextTts) {
      // Finish THIS assistant segment and detach it so a later segment
      // (e.g. the final answer after a tool call) starts a fresh live TTS
      // turn instead of being dropped by a stale `_liveTurnFinished`.
      final finishedTurn = _liveTurn;
      _liveTurn = null;
      _liveTurnText = null;
      _liveTurnFinished = false;
      finishedTurn?.finish();
    } else if (_wholeTextTts) {
      final whole = _wholeText.trim();
      _wholeText = '';
      if (whole.isNotEmpty) _enqueueSpeech(whole);
      _chunker.clear();
      _heldFirstChunk = '';
    } else {
      final rest = _chunker.flush();
      if (rest != null) _enqueueOrHoldFirst(rest);
      if (_heldFirstChunk.isNotEmpty) {
        final held = _heldFirstChunk;
        _heldFirstChunk = '';
        _enqueueSpeech(held);
      }
    }
    _emit(const VoiceLiveAssistantTurnCompleteEvent());
    _segmentSawDelta = false;
    _assistantRunActive = false;
    final broke = _breakRequested;
    _resetReplyCommand();
    if (broke && _pendingSpeech == 0 && !_suspended) {
      _latencyEnd(TurnLatencyStatus.incomplete);
      turn.startListening();
      return;
    }
    if (_ignoreEmitted && _pendingSpeech == 0 && !_suspended) {
      _latencyEnd(TurnLatencyStatus.incomplete);
      turn.startListening();
      return;
    }
    // A run can end with no speakable text — a provider error (for example an
    // audio message sent to a model without audio input) or an empty answer.
    // Never leave the turn stuck in `thinking`: return to listening and
    // surface the actionable error.
    if (_pendingSpeech == 0 &&
        !_muteAssistantDeltas &&
        !_endCallEmitted &&
        !_suspended) {
      if (!_sawDelta) {
        _emit(
          const VoiceLiveErrorEvent(
            'The voice model returned no answer. Check that the active model '
            'supports audio input.',
          ),
        );
        _latencyEnd(TurnLatencyStatus.failed);
      } else {
        // The reply finished playing before the run completion landed.
        _maybeCompleteLatency();
      }
      turn.startListening();
    }
    _maybeCompleteLatency();
  }

  void _enqueueSpeech(String rawText) {
    final text = sanitizeSpeechText(rawText);
    if (text.isEmpty) return;
    final generation = _generation;
    final seq = ++_speechSeq;
    final enqueuedAt = DateTime.now();
    _log('tts enqueue #$seq chars=${text.length} text="$text"');
    // Start synthesis immediately for EVERY sentence: playback below stays
    // strictly ordered via [_speakChain], while network latency of later
    // sentences overlaps the first one. Non-streaming TTS endpoints answer
    // only after the whole sentence is generated, so serializing requests
    // made an N-sentence reply wait N × the endpoint latency.
    final iterator = StreamIterator<Uint8List>(
      tts.synthesize(text, voice: config.voice),
    );
    _ttsIterators.add(iterator);
    final firstChunk = _acquireTtsStart().then((_) async {
      try {
        return await _nextChunk(iterator);
      } finally {
        _releaseTtsStart();
      }
    });
    _pendingSpeech++;
    _speakChain = _speakChain.then((_) async {
      try {
        if (!_isActive(generation)) return;
        final first = await firstChunk;
        final firstMs = DateTime.now().difference(enqueuedAt).inMilliseconds;
        if (!_isActive(generation)) return;
        if (first is! bool) {
          _emitTtsError(generation, first);
          return;
        }
        if (!first) {
          _log('tts empty #$seq after_ms=$firstMs');
          return;
        }
        final playbackGate = await _beginPlaybackTurn();
        if (!_isActive(generation)) {
          if (!playbackGate.isCompleted) playbackGate.complete();
          return;
        }
        try {
          _log('tts first chunk #$seq after_ms=$firstMs');
          _latency.markFirstTtsAudio(_latencyClock.elapsed);
          // Smart-turn output gate: an unconfirmed turn-end score holds the
          // reply audio until the decision settles (C1).
          await _awaitOutputGate(generation);
          if (!_isActive(generation)) return;
          _beginPlayedSegment(text);
          final playStarted = DateTime.now();
          _log(
            'play start #$seq queue_wait_ms='
            '${playStarted.difference(enqueuedAt).inMilliseconds}',
          );
          final streamingSink = sink is VoiceStreamingAudioSink
              ? sink as VoiceStreamingAudioSink
              : null;
          if (streamingSink != null) {
            // One continuous native PCM graph: enqueue every chunk as soon as
            // TTS emits it, then drain once at the end of this utterance.
            await _playChunkTo(iterator.current, generation);
            while (true) {
              final next = await _nextChunk(iterator);
              if (!_isActive(generation)) break;
              if (next is! bool) {
                _emitTtsError(generation, next);
                break;
              }
              if (!next) break;
              await _playChunkTo(iterator.current, generation);
            }
            await streamingSink.drain();
            if (_speechPlayStartedAt != null) {
              _addPlayedMs(
                DateTime.now().difference(_speechPlayStartedAt!).inMilliseconds,
              );
              _speechPlayStartedAt = null;
            }
            _log(
              'play done #$seq ms='
              '${DateTime.now().difference(playStarted).inMilliseconds} '
              'streamed=true',
            );
          } else {
            final chunkWatch = Stopwatch()..start();
            final playedFirst = await _playChunkTo(iterator.current, generation);
            if (playedFirst) {
              _addPlayedMs(chunkWatch.elapsedMilliseconds);
              _speechPlayStartedAt = null;
            }
            _log(
              'play done #$seq ms='
              '${DateTime.now().difference(playStarted).inMilliseconds}',
            );
            while (true) {
              final next = await _nextChunk(iterator);
              if (!_isActive(generation)) break;
              if (next is! bool) {
                _emitTtsError(generation, next);
                break;
              }
              if (!next) break;
              chunkWatch.reset();
              _speechPlayStartedAt = DateTime.now();
              final played = await _playChunkTo(iterator.current, generation);
              if (played) {
                _addPlayedMs(chunkWatch.elapsedMilliseconds);
              }
              _speechPlayStartedAt = null;
            }
          }
        } finally {
          if (identical(_activePlaybackGate, playbackGate)) {
            _activePlaybackGate = null;
          }
          if (!playbackGate.isCompleted) playbackGate.complete();
        }
      } on Object catch (error) {
        _emitTtsError(generation, error);
      } finally {
        _ttsIterators.remove(iterator);
        await iterator.cancel();
        // Old-generation jobs must not touch the next turn's pending count.
        if (_isActive(generation)) {
          if (_pendingSpeech > 0) _pendingSpeech--;
          // A suspended reply is not finished: its held audio still plays on
          // resume (C2), so the turn stays open.
          if (_pendingSpeech == 0 && !_suspended) {
            _replyFullyPlayed = true;
            _clearPlaybackPosition();
            _maybeCompleteLatency();
            turn.startListening();
          }
        }
      }
    });
  }

  /// Serializes audio playback across every voice agent in the process:
  /// one agent speaks at a time, so a reply triggered while a peer is still
  /// talking waits in line instead of overlapping it.
  static Future<void> _playbackQueue = Future<void>.value();
  Completer<void>? _activePlaybackGate;

  Future<Completer<void>> _beginPlaybackTurn() async {
    final previous = _playbackQueue;
    final gate = Completer<void>();
    _playbackQueue = previous.then((_) => gate.future);
    await previous;
    _activePlaybackGate = gate;
    return gate;
  }

  void _releasePlaybackGate() {
    final gate = _activePlaybackGate;
    _activePlaybackGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  Future<void> _acquireTtsStart() async {
    final limit = config.maxConcurrentTts < 1 ? 1 : config.maxConcurrentTts;
    if (_activeTtsStarts < limit) {
      _activeTtsStarts++;
      return;
    }
    final waiter = Completer<void>();
    _ttsStartWaiters.add(waiter);
    await waiter.future;
  }

  void _releaseTtsStart() {
    if (_ttsStartWaiters.isNotEmpty) {
      _ttsStartWaiters.removeAt(0).complete();
      return;
    }
    if (_activeTtsStarts > 0) _activeTtsStarts--;
  }

  /// Captures a chunk/end/error as a value so an early synthesis failure
  /// never becomes an unhandled async error while the job waits in queue.
  Future<Object> _nextChunk(StreamIterator<Uint8List> iterator) async {
    try {
      return await iterator.moveNext();
    } on Object catch (error) {
      return error;
    }
  }

  void _emitTtsError(int generation, Object error) {
    if (_isActive(generation)) {
      _log('tts error: $error');
      _latencyEnd(TurnLatencyStatus.failed);
      _emit(VoiceLiveErrorEvent('TTS failed: $error'));
    }
  }

  void _onBargeInCancel() {
    if (_canSuspend) {
      // Suspend instead of cancelling: the generation keeps running and its
      // audio is held back until the interrupting transcript decides (C2).
      _log('barge-in suspend');
      _suspendReply();
      return;
    }
    _log('barge-in cancel');
    final truncation = playedTruncation;
    _latencyEnd(TurnLatencyStatus.cancelled);
    _generation++;
    _pendingSpeech = 0;
    _chunker.clear();
    _heldFirstChunk = '';
    _wholeText = '';
    _resetControlState();
    _speakChain = Future<void>.value();
    _clearPlaybackPosition();
    _muteAssistantDeltas = true;
    _interruptAssistant();
    unawaited(_cancelTts());
    unawaited(sink.clear());
    _emitPlayedTruncation(truncation);
  }

  void _interruptAssistant() {
    final bridge = chat;
    if (bridge is VoiceChatInterrupt) {
      (bridge as VoiceChatInterrupt).interruptAssistant();
    }
  }

  Future<void> _cancelTts() async {
    _releasePlaybackGate();
    final iterators = _ttsIterators.toList();
    _ttsIterators.clear();
    for (final iterator in iterators) {
      await iterator.cancel();
    }
  }

  bool _isActive(int generation) => _started && generation == _generation;

  void _emit(VoiceLiveEvent event) {
    if (_events.isClosed) return;
    // The event stream is synchronous, so a listener that calls back into the
    // session (interrupt, submit, ...) would re-enter the controller. Queue the
    // nested event and fire it right after the current one instead.
    if (_emitting) {
      _emitQueue.add(event);
      return;
    }
    _emitting = true;
    try {
      _events.add(event);
      while (_emitQueue.isNotEmpty) {
        _events.add(_emitQueue.removeAt(0));
      }
    } finally {
      _emitting = false;
    }
  }

  /// Stops the session and closes the event stream.
  Future<void> dispose() async {
    await stop();
    final ttsClient = tts;
    if (ttsClient is VoiceTtsLifecycle) {
      await (ttsClient as VoiceTtsLifecycle).close();
    }
    await _events.close();
  }
}

/// One played utterance of the current reply and how much of it reached the
/// speaker (milliseconds of audio, not counting any replayed rewind).
final class _PlayedSegment {
  _PlayedSegment(this.text);

  /// Text of the utterance as sent to TTS.
  final String text;

  /// Milliseconds of this utterance that were actually played.
  var playedMs = 0;
}
