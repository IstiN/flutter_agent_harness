// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/aiin_voice_stream.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/voice_chat_subagent.dart';
import 'package:fa/services/voice_room_echo.dart';
import 'package:fa/services/voice_vad.dart';
import 'package:fa_stream_audio/fa_stream_audio.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// One tool call made by a voice agent while a call is active — surfaced in
/// the Voice Chat stage so the user can see what the agent is doing.
class VoiceToolActivity {
  /// Creates an immutable tool-activity row.
  const VoiceToolActivity({
    required this.id,
    required this.name,
    required this.summary,
    this.running = true,
    this.isError = false,
    this.result = '',
  });

  /// Tool-call id (the agent event's `toolCallId`).
  final String id;

  /// Tool name (e.g. `bash`, `web_search`).
  final String name;

  /// Short argument digest (command/path/query...).
  final String summary;

  /// Whether the call is still executing.
  final bool running;

  /// Whether the finished call returned an error.
  final bool isError;

  /// Short result preview (text content, capped).
  final String result;

  VoiceToolActivity copyWith({
    bool? running,
    bool? isError,
    String? result,
    String? summary,
  }) => VoiceToolActivity(
    id: id,
    name: name,
    summary: summary ?? this.summary,
    running: running ?? this.running,
    isError: isError ?? this.isError,
    result: result ?? this.result,
  );
}

/// Process-wide microphone ownership: only one [VoiceLiveService] may drive
/// the native recorder at a time. Waiters are resumed when the owner
/// releases the lease, so two live voice agents never race into
/// `PlatformException(busy, a recording is already in progress)`.
final class _VoiceMicLease {
  VoiceLiveService? owner;
  final List<VoiceLiveService> waiters = [];

  bool acquire(VoiceLiveService service) {
    if (owner == null || identical(owner, service)) {
      owner = service;
      waiters.remove(service);
      return true;
    }
    if (!waiters.contains(service)) waiters.add(service);
    return false;
  }

  void cancelWaiter(VoiceLiveService service) {
    waiters.remove(service);
  }

  void release(VoiceLiveService service) {
    if (!identical(owner, service)) return;
    owner = null;
    final pending = List<VoiceLiveService>.of(waiters);
    waiters.clear();
    for (final waiter in pending) {
      if (!waiter._canRetryMicAfterWait) continue;
      unawaited(waiter._startRecording());
      break;
    }
  }
}

/// App-side owner of the voice2voice live session.
///
/// Production uses the existing media slots and a dedicated **voice-chat
/// subagent**:
/// - ASR resolves through [AgentService.resolveAsrTranscriber] (the
///   `transcription` slot / provider fallback);
/// - TTS resolves through [AgentService.mediaGateway] (`audioTts` slot);
/// - the subagent runs on the `voice` routing model ([VoiceChatSubagent]),
///   only speaks, and forwards heavy operations to the main agent through
///   `send_to_main_agent`;
/// - assistant deltas come from [AgentVoiceChatBridge] and are chunked by
///   `fa_voice` into streamed TTS playback.
///
/// The current microphone edge is turn-based (the existing [AsrApi]
/// recording → `submitUtterance`), so it works on every platform that
/// already supports the composer mic; a true PCM edge can replace the
/// source later through the same `fa_voice` contracts.
/// One spoken/transcribed turn kept for the shared call transcript UI.
class VoiceTranscriptEntry {
  /// Creates an entry.
  const VoiceTranscriptEntry({
    required this.role,
    required this.text,
    required this.at,
  });

  /// `user` or `assistant`.
  final String role;

  /// Spoken/transcribed text.
  final String text;

  /// When the entry happened.
  final DateTime at;
}

class _PendingPeerSpeech {
  final List<String> segments = [];
  bool direct = false;
}

class VoiceLiveService extends ChangeNotifier {
  /// Creates the service over the active [AgentService].
  VoiceLiveService({
    this.service,
    AsrApi? asr,
    VoiceAudioSink? sink,
    VoiceSttClient? stt,
    VoiceTtsClient? tts,
    VoiceChatBridge? chat,
    VoicePauseDetector? pauseDetector,
    this.directAudioInput,
    this.levelPollInterval = const Duration(milliseconds: 80),
    int? voiceContextWindowCap,
    VoiceActivityScorer? vadScorer,
  }) : _vadScorerOverride = vadScorer,
       voiceContextWindowCap =
           voiceContextWindowCap ??
           service?.voiceContextWindowCap ??
           defaultVoiceContextWindowCap,
       _asr = asr ?? createAsrService(),
       _sinkOverride = sink,
       _sttOverride = stt,
       _ttsOverride = tts,
       _chatOverride = chat,
       _pauseDetector =
           pauseDetector ??
           VoicePauseDetector(
             speechThreshold: 0.18,
             minSpeech: const Duration(milliseconds: 160),
             minPeak: 0.28,
             silence: const Duration(milliseconds: 1800),
           );

  /// The active chat service (null in unit tests supplying all overrides).
  final AgentService? service;

  final AsrApi _asr;
  final VoiceAudioSink? _sinkOverride;
  final VoiceSttClient? _sttOverride;
  final VoiceTtsClient? _ttsOverride;
  final VoiceChatBridge? _chatOverride;
  final VoiceActivityScorer? _vadScorerOverride;
  final VoicePauseDetector _pauseDetector;
  VoiceActivityScorer? _vadScorer;
  bool _vadInitStarted = false;
  bool _vadActive = false;
  bool _liveTextTts = false;
  final VoiceVadDetector _vadDetector = VoiceVadDetector();
  final List<int> _vadBytes = [];
  final List<Uint8List> _vadQueue = [];
  bool _vadDraining = false;
  bool _peerVadActive = false;
  final Stopwatch _micRmsWatch = Stopwatch()..start();
  double _micRmsPeak = 0;
  _FlutterVoiceAudioSink? _flutterSink;
  bool _playbackPaused = false;
  bool _pausedWhileSpeaking = false;
  Timer? _monitorTimer;
  bool _bargeInMonitor = false;
  bool _continuationMonitor = false;
  bool _continuationInterrupted = false;
  bool _interruptionDetected = false;
  bool _monitorDucked = false;
  bool _vadCandidate = false;
  String _pendingBargeText = '';
  String? _pendingArchiveAudio;
  DateTime? _turnSubmittedAt;
  bool _firstPartialLatencyLogged = false;
  bool _firstDeltaLatencyLogged = false;
  bool _firstSpokenLatencyLogged = false;
  final BytesBuilder _assistantAudioArchive = BytesBuilder(copy: false);
  int _assistantAudioBytes = 0;
  Future<void>? _archiveChain;
  int _archiveTakeCounter = 0;
  final List<({String text, DateTime at})> _recentSelfSpoken = [];
  final List<VoiceTranscriptEntry> _transcriptLines = [];

  /// Active voice-room services in this process (each live call registers).
  static final List<VoiceLiveService> _room = [];
  static DateTime? _liveSttRetiredAt;

  /// Snapshot of active live voice calls (for prompt / transcript routing).
  static List<VoiceLiveService> get activeVoiceRoom => List.unmodifiable(_room);

  String _roomTitle = '';
  String _roomFolder = '';
  String _currentSpokenText = '';
  String? _interruptedSpeech;
  int? _interruptedAtMs;
  final List<({String text, DateTime at})> _recentPeerSpeech = [];
  final Map<String, String> _recentPeerNames = {};
  final Map<String, _PendingPeerSpeech> _pendingPeerSpeech = {};

  /// Updates the human identity of this voice agent for the room prompt and
  /// transcript attribution (folder preferred over session hash).
  void setRoomIdentity({required String title, required String folder}) {
    _roomTitle = title;
    _roomFolder = folder;
  }

  /// Folder (or title) shown in the multi-agent transcript/prompt — never a
  /// raw session hash when a folder/title is known.
  String get roomLabel {
    if (_roomFolder.trim().isNotEmpty) return _roomFolder.trim();
    if (_roomTitle.trim().isNotEmpty) return _roomTitle.trim();
    final cwd = service?.currentSessionCwd;
    if (cwd != null && cwd.trim().isNotEmpty) {
      final parts = cwd.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty);
      if (parts.isNotEmpty) return parts.last;
    }
    return 'voice';
  }

  /// Test override for the "transcription = same as main connection"
  /// direct-audio mode; null reads the live transcription slot.
  final bool? directAudioInput;

  /// Interval between microphone-level samples for pause detection.
  final Duration levelPollInterval;

  /// Separate context-window limit for the voice child session (tokens):
  /// the main session may use the full 500k model window, the call stays
  /// small (default 200k) so prompts stay fast.
  final int voiceContextWindowCap;

  bool get _sendsAudioDirectly =>
      directAudioInput ?? (service?.transcriptionUsesMainConnection ?? false);

  VoiceLiveSession? _session;
  AgentVoiceChatBridge? _ownedBridge;
  VoiceChatSubagent? _ownedVoiceSubagent;
  StreamSubscription<VoiceLiveEvent>? _events;
  var _active = false;
  var _recording = false;
  var _muted = false;
  var _state = VoiceTurnState.idle;
  var _transcript = '';
  var _assistant = '';
  var _assistantLineOpen = false;
  var _assistantTurnCompleted = false;
  String? _error;
  var _needsAsrModel = false;
  var _needsTtsModel = false;
  Timer? _levelTimer;
  Timer? _autoListenTimer;
  var _levelPollInFlight = false;
  var _meterLevel = 0.0;
  var _wavePhase = 0.0;
  Stopwatch? _recordingWatch;
  DateTime? _callStartedAt;
  Timer? _callTimer;
  Uint8List? _pendingAudioBytes;
  String? _pendingAudioFilename;
  var _audioFallbackAttempted = false;
  AiinRealtimeStSession? _liveStt;
  AsrLivePcmTap? _livePcmTap;
  var _turnGeneration = 0;
  var _micSuspended = false;
  var _micRequest = 0;
  List<VoiceToolActivity> _toolActivities = const [];
  void Function()? _toolUnsubscribe;

  static final _VoiceMicLease _micLease = _VoiceMicLease();

  /// Whether this agent is parked (another voice agent owns the call's
  /// microphone). Parked agents stay live for TTS and inter-agent mail but
  /// do not open the native recorder.
  bool get micSuspended => _micSuspended;

  /// Latest tool calls made by this voice agent (newest first, capped).
  List<VoiceToolActivity> get toolActivities => _toolActivities;

  /// Parks/unparks this agent's microphone use (called by the voice-agent
  /// hub as the roster selection changes).
  void setMicSuspended(bool suspended) {
    if (_micSuspended == suspended) return;
    _micSuspended = suspended;
    if (suspended) {
      _micRequest++;
      _autoListenTimer?.cancel();
      _autoListenTimer = null;
      _micLease.cancelWaiter(this);
      if (_recording || identical(_micLease.owner, this)) {
        _recording = false;
        _transcript = '';
        _stopLevelPolling();
        unawaited(_cancelLiveStt());
        unawaited(
          _asr
              .stopRecording()
              .then<void>((_) {}, onError: (Object _) {})
              .whenComplete(() => _micLease.release(this)),
        );
      }
      notifyListeners();
      return;
    }
    notifyListeners();
    if (_active &&
        !_recording &&
        !_muted &&
        !needsModelSetup &&
        _error == null) {
      if (_state == VoiceTurnState.listening) {
        unawaited(_startRecording());
      } else if (_state == VoiceTurnState.speaking ||
          _state == VoiceTurnState.thinking) {
        _scheduleMonitorForState();
      }
    }
  }

  bool get _canRetryMicAfterWait =>
      _active &&
      !_recording &&
      !_muted &&
      !_micSuspended &&
      !needsModelSetup &&
      _state == VoiceTurnState.listening;

  /// Elapsed time of the active live call (zero when idle).
  Duration get callElapsed => _callStartedAt == null
      ? Duration.zero
      : DateTime.now().difference(_callStartedAt!);

  /// Whether a live session is running.
  bool get isActive => _active;

  /// Whether the microphone is currently recording a turn.
  bool get isRecording => _recording;

  /// Whether the microphone is muted.
  bool get muted => _muted;

  /// Current turn state.
  VoiceTurnState get state => _state;

  /// Latest recognised user transcript.
  String get transcript => _transcript;

  /// Ordered spoken/transcribed turns of this agent for the shared call
  /// transcript in the Voice Chat panel (kept across calls in-process).
  List<VoiceTranscriptEntry> get transcriptLines =>
      List.unmodifiable(_transcriptLines);

  /// Streamed assistant answer text (what is being spoken).
  String get assistantText => _assistant;

  /// Latest recoverable error (inline in the overlay).
  String? get error => _error;

  /// Whether the live session is waiting for a configured ASR model.
  bool get needsAsrModel => _needsAsrModel;

  /// Whether the live session is waiting for a configured TTS model.
  bool get needsTtsModel => _needsTtsModel;

  /// Whether either voice model must be chosen before audio can flow.
  bool get needsModelSetup => _needsAsrModel || _needsTtsModel;

  /// Latest normalized microphone level (0..1) for the waveform.
  double get meterLevel => _meterLevel;

  /// Monotonic 0..1 phase for the listening waveform animation, advanced on
  /// each microphone-level poll (no wall-clock ticker: deterministic in
  /// tests, alive while the real mic meter streams).
  double get wavePhase => _wavePhase;

  /// Starts a live session (or stops it when already active).
  Future<void> toggle() => _active ? stop() : start();

  /// Starts the session and opens the first recording turn.
  ///
  /// When the ASR or TTS media slot is not configured, the overlay opens in
  /// a setup state instead of recording: the voice models are chosen
  /// explicitly (never silently falling back to an unrelated provider).
  Future<void> start() async {
    if (_active) return;
    _error = null;
    _transcript = '';
    _assistant = '';
    final chat = _chatOverride ?? _buildBridge();
    if (chat == null) return;
    if (!await _checkModelSetup()) {
      _active = true;
      _state = VoiceTurnState.idle;
      notifyListeners();
      return;
    }
    await _beginSession(chat);
  }

  /// Re-checks the model setup after a settings pick and continues the
  /// pending session when both voice models are now configured.
  Future<void> refreshModelSetup() async {
    if (!_active || !needsModelSetup || _session != null) return;
    final chat = _ownedBridge ?? _chatOverride ?? _buildBridge();
    if (chat == null) return;
    if (!await _checkModelSetup()) {
      notifyListeners();
      return;
    }
    await _beginSession(chat);
  }

  Future<bool> _checkModelSetup() async {
    _needsAsrModel = false;
    _needsTtsModel = false;
    final chatService = service;
    if (chatService != null) {
      if (_sttOverride == null && !_sendsAudioDirectly) {
        _needsAsrModel = await chatService.resolveAsrTranscriber() == null;
      }
      if (_ttsOverride == null) {
        final gateway = chatService.mediaGateway;
        _needsTtsModel =
            gateway == null ||
            await gateway.endpointFor(MediaSlot.audioTts) == null;
      }
    }
    return !needsModelSetup;
  }

  Future<void> _beginSession(VoiceChatBridge chat) async {
    final model =
        _ownedVoiceSubagent?.agent.state.model ?? service?.agent.state.model;
    debugPrint(
      '[voice] begin model=${model?.id} provider=${model?.provider} '
      'baseUrl=${model?.baseUrl} '
      'thinking=${model?.thinkingLevel ?? 'off'} reasoning=${model?.reasoning}',
    );
    final mediaStore = service?.mediaModelsStore;
    final ttsSlot = mediaStore?.overrideFor(MediaSlot.audioTts);
    final sessionVoice = mediaStore?.voiceSessionSettings(service?.sessionId);
    var streamingTts = false;
    MediaEndpoint? ttsEndpoint;
    final gateway = service?.mediaGateway;
    if (_ttsOverride == null && gateway != null) {
      ttsEndpoint = await gateway.endpointFor(MediaSlot.audioTts);
      streamingTts =
          ttsEndpoint != null && useAiinTtsStreamEndpoint(ttsEndpoint);
    }
    _liveTextTts = streamingTts;
    if (streamingTts && gateway != null && ttsEndpoint != null) {
      final warmVoice =
          (sessionVoice?.voice != null && sessionVoice!.voice!.isNotEmpty)
          ? sessionVoice.voice
          : ttsSlot?.voice;
      unawaited(gateway.prewarmAiinTtsSession(ttsEndpoint, voice: warmVoice));
    }
    final flutterSink = _sinkOverride == null
        ? _FlutterVoiceAudioSink(
            speed: () {
              final store = service?.mediaModelsStore;
              return store
                      ?.voiceSessionSettings(service?.sessionId)
                      ?.voiceSpeed ??
                  store?.overrideFor(MediaSlot.audioTts)?.voiceSpeed ??
                  1.0;
            },
            onPcm: _recordAssistantPcm,
            onEvent: _onTtsSideEvent,
          )
        : null;
    _flutterSink = flutterSink;
    _playbackPaused = false;
    final session = VoiceLiveSession(
      sink: _sinkOverride ?? flutterSink!,
      stt: _sttOverride ?? _GatewayVoiceStt(service!),
      tts:
          _ttsOverride ??
          _GatewayVoiceTts(
            service!,
            wholeTextStreaming: streamingTts,
            liveTtsEndpoint: streamingTts ? ttsEndpoint : null,
            onEvent: _onTtsSideEvent,
          ),
      chat: chat,
      config: VoiceLiveConfig(
        language: _effectiveVoiceLanguage(sessionVoice, ttsSlot),
        voice: (sessionVoice?.voice?.isNotEmpty ?? false)
            ? sessionVoice!.voice
            : ttsSlot?.voice,
        logger: debugPrint,
        minFirstChunkChars: 24,
        transcriptFilter: (text) => _looksLikePeerEcho(text) ? '' : text,
        transcriptDecorator: _decorateUserTranscript,
      ),
    );
    await _ownedVoiceSubagent?.start();
    _session = session;
    _events = session.events.listen(_onEvent);
    await session.start();
    _active = true;
    if (!_room.contains(this)) _room.add(this);
    _callStartedAt = DateTime.now();
    _archiveVoiceEvent('session_start', {
      'model': model?.id,
      'provider': model?.provider,
      'streamingTts': streamingTts,
      'sessionId': service?.sessionId,
    });
    _callTimer?.cancel();
    _callTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_active) notifyListeners();
    });
    _state = VoiceTurnState.listening;
    notifyListeners();
    await _startRecording();
  }

  VoiceChatBridge? _buildBridge() {
    final chatService = service;
    if (chatService == null) {
      _error = 'No active chat service for voice mode.';
      notifyListeners();
      return null;
    }
    final subagent = VoiceChatSubagent(
      service: chatService,
      contextWindowCap: voiceContextWindowCap,
      playbackStatus: () => _session?.playbackStatus() ?? 'idle',
      liveAgentsSummary: _buildLiveAgentsSummary,
      voiceStreamControl: _handleVoiceStreamAction,
      peerMessageSender: _deliverPeerMessage,
    );
    _ownedVoiceSubagent = subagent;
    _attachToolEvents(subagent);
    final bridge = AgentVoiceChatBridge(
      agent: subagent.agent,
      steer: (text) => subagent.steerUserText(text),
      steerAudio: subagent.steerUserAudio,
      continueText: (text) => subagent.continueUserText(text),
    );
    _ownedBridge = bridge;
    return bridge;
  }

  void _attachToolEvents(VoiceChatSubagent subagent) {
    _detachToolEvents();
    _toolUnsubscribe = subagent.agent.subscribe((event, _) {
      _onVoiceAgentEvent(event);
    });
  }

  void _detachToolEvents() {
    _toolUnsubscribe?.call();
    _toolUnsubscribe = null;
  }

  void _onVoiceAgentEvent(AgentEvent event) {
    if (event is ToolExecutionStartEvent) {
      _upsertToolActivity(
        VoiceToolActivity(
          id: event.toolCallId,
          name: event.toolName,
          summary: _voiceToolArgsSummary(event.args),
        ),
      );
      return;
    }
    if (event is ToolExecutionUpdateEvent) {
      final existing = _toolActivities
          .where((activity) => activity.id == event.toolCallId)
          .firstOrNull;
      if (existing == null) return;
      final preview = _voiceToolResultPreview(event.partialResult);
      _upsertToolActivity(
        existing.copyWith(
          summary: existing.summary.isEmpty
              ? _voiceToolArgsSummary(event.args)
              : existing.summary,
          result: preview.isEmpty ? existing.result : preview,
        ),
      );
      return;
    }
    if (event is ToolExecutionEndEvent) {
      final existing = _toolActivities
          .where((activity) => activity.id == event.toolCallId)
          .firstOrNull;
      _upsertToolActivity(
        (existing ??
                VoiceToolActivity(
                  id: event.toolCallId,
                  name: event.toolName,
                  summary: '',
                ))
            .copyWith(
              running: false,
              isError: event.isError,
              result: _voiceToolResultPreview(event.result),
            ),
      );
    }
  }

  void _upsertToolActivity(VoiceToolActivity activity) {
    final next = [
      activity,
      ..._toolActivities.where((existing) => existing.id != activity.id),
    ];
    _toolActivities = List.unmodifiable(next.take(5));
    notifyListeners();
  }

  String _voiceToolArgsSummary(Map<String, dynamic> args) {
    const preferred = [
      'command',
      'cmd',
      'path',
      'file_path',
      'query',
      'pattern',
      'url',
      'name',
      'title',
      'session',
    ];
    for (final key in preferred) {
      final value = args[key];
      if (value == null) continue;
      final text = value.toString().trim();
      if (text.isEmpty) continue;
      return _oneLine(text, 96);
    }
    if (args.isEmpty) return '';
    return _oneLine(args.toString(), 96);
  }

  String _voiceToolResultPreview(ToolExecutionResult result) {
    final text = result.content
        .whereType<TextContent>()
        .map((block) => block.text.trim())
        .where((text) => text.isNotEmpty)
        .join(' ');
    if (text.isEmpty) return '';
    return _oneLine(text, 140);
  }

  bool _looksLikeSelfEcho(String partial) {
    if (compactVoiceSpeech(partial).length < 3) return false;
    final now = DateTime.now();
    _recentSelfSpoken.removeWhere(
      (entry) => now.difference(entry.at) > const Duration(seconds: 30),
    );
    if (_currentSpokenText.isNotEmpty &&
        looksLikeSpokenEcho(partial, _currentSpokenText)) {
      return true;
    }
    for (final entry in _recentSelfSpoken) {
      if (looksLikeSpokenEcho(partial, entry.text)) return true;
    }
    return false;
  }

  /// Removes the leading acoustic echo of this agent's own speech from a
  /// transcript (playback can continue during an interruption, so STT may
  /// mix the agent's words followed by the user's words). Returns the
  /// remaining user speech, or '' when the transcript is pure echo.
  String _stripSelfEcho(String text) {
    final now = DateTime.now();
    _recentSelfSpoken.removeWhere(
      (entry) => now.difference(entry.at) > const Duration(seconds: 30),
    );
    final interrupted = _interruptedSpeech?.trim() ?? '';
    final spoken = <String>[
      for (final entry in _recentSelfSpoken) entry.text,
      if (_currentSpokenText.trim().isNotEmpty) _currentSpokenText,
      if (interrupted.isNotEmpty) interrupted,
    ];
    return stripLeadingVoiceEcho(text, spoken);
  }

  void _setBargeInDucked(bool ducked) {
    if (_monitorDucked == ducked) return;
    _monitorDucked = ducked;
    unawaited(_flutterSink?.setDucked(ducked) ?? Future<void>.value());
  }

  void _cancelMonitorTake() {
    _setBargeInDucked(false);
    _pendingBargeText = '';
    _vadCandidate = false;
    _bargeInMonitor = false;
    _continuationMonitor = false;
    _continuationInterrupted = false;
    if (!_recording) return;
    _recording = false;
    _transcript = '';
    _micRequest++;
    _stopLevelPolling();
    unawaited(_cancelLiveStt());
    unawaited(
      _asr
          .stopRecording()
          .then<void>((_) {}, onError: (Object _) {})
          .whenComplete(() => _micLease.release(this)),
    );
  }

  void _scheduleMonitorForState() {
    _monitorTimer?.cancel();
    _monitorTimer = null;
    if (!_active ||
        _recording ||
        _muted ||
        _micSuspended ||
        needsModelSetup ||
        _error != null) {
      return;
    }
    final bargeIn = _state == VoiceTurnState.speaking;
    final continuation = _state == VoiceTurnState.thinking;
    if (!bargeIn && !continuation) return;
    _monitorTimer = Timer(const Duration(milliseconds: 120), () {
      _monitorTimer = null;
      if (!_active || _recording || _muted || _micSuspended) return;
      if (bargeIn && _state == VoiceTurnState.speaking) {
        unawaited(_startRecording(bargeIn: true));
      } else if (continuation && _state == VoiceTurnState.thinking) {
        unawaited(_startRecording(continuation: true));
      }
    });
  }

  bool get _canListenNow =>
      _state == VoiceTurnState.listening ||
      (_playbackPaused && _state == VoiceTurnState.speaking);

  Future<void> _startRecording({
    bool manual = false,
    bool bargeIn = false,
    bool continuation = false,
  }) async {
    _autoListenTimer?.cancel();
    _autoListenTimer = null;
    _monitorTimer?.cancel();
    _monitorTimer = null;
    if (!_active || _recording || _muted || _micSuspended) return;
    if (!manual) {
      if (bargeIn && _state != VoiceTurnState.speaking) return;
      if (continuation && _state != VoiceTurnState.thinking) return;
      if (!bargeIn && !continuation && !_canListenNow) return;
    }
    final request = ++_micRequest;
    bool stillWanted() =>
        _active &&
        !_muted &&
        !_micSuspended &&
        request == _micRequest &&
        (manual ||
            (bargeIn && _state == VoiceTurnState.speaking) ||
            (continuation && _state == VoiceTurnState.thinking) ||
            (!bargeIn && !continuation && _canListenNow));
    if (!_micLease.acquire(this)) {
      if ((bargeIn || continuation) &&
          _active &&
          !_muted &&
          !_micSuspended &&
          !needsModelSetup &&
          _error == null) {
        _scheduleMonitorForState();
      }
      return;
    }
    try {
      final ok = await _asr.requestAccess();
      if (!ok) {
        _micLease.release(this);
        _error = 'Microphone access was denied.';
        notifyListeners();
        return;
      }
      if (!stillWanted()) {
        _micLease.release(this);
        return;
      }
      await _asr.startRecording();
      if (!stillWanted()) {
        try {
          await _asr.stopRecording();
        } on Object {
          // Best effort — the turn was cancelled while the mic opened.
        }
        _micLease.release(this);
        return;
      }
      // Precompute the compact main-session snapshot while the user is
      // still recording, so the voice turn does not walk the main
      // transcript after STT.
      _ownedVoiceSubagent?.prepareTurnContext();
      _turnGeneration++;
      _recording = true;
      _firstPartialLatencyLogged = false;
      _bargeInMonitor = bargeIn;
      if (bargeIn) {
        _vadDetector.reset();
        _vadBytes.clear();
        _vadQueue.clear();
        _vadCandidate = false;
        _setBargeInDucked(false);
      }
      _continuationMonitor = continuation;
      _continuationInterrupted = false;
      _interruptionDetected = false;
      _pendingBargeText = '';
      _recordingWatch = Stopwatch()..start();
      _transcript = '';
      _error = null;
      if (!bargeIn && !continuation) {
        _state = VoiceTurnState.listening;
      }
      _pauseDetector.reset();
      _meterLevel = 0;
      _wavePhase = 0;
      _startLevelPolling();
      notifyListeners();
      await _startLiveStt();
    } on Object catch (error) {
      _micLease.release(this);
      _stopLevelPolling();
      _error = 'Microphone unavailable: $error';
      notifyListeners();
    }
  }

  Future<void> _ensureVad() async {
    if (_vadInitStarted) return;
    _vadInitStarted = true;
    if (_vadScorerOverride == null &&
        defaultTargetPlatform != TargetPlatform.macOS) {
      // Native AEC is wired for macOS; other platforms keep the text echo
      // fallback until their AEC capture lands.
      _vadActive = false;
      return;
    }
    final scorer = _vadScorerOverride ?? SileroVadScorer();
    try {
      await scorer.init();
      _vadScorer = scorer;
      _vadActive = true;
      debugPrint('[voice] Silero VAD ready model=${scorer.runtimeType}');
    } on Object catch (error) {
      debugPrint(
        '[voice] Silero VAD unavailable ($error); energy VAD fallback',
      );
      final fallback = EnergyVadScorer();
      try {
        await fallback.init();
      } on Object {
        // ignore
      }
      _vadScorer = fallback;
      _vadActive = true;
    }
  }

  void _logMicPcm(Uint8List pcm) {
    final rms = pcm16Rms(pcm);
    if (rms > _micRmsPeak) _micRmsPeak = rms;
    if (_micRmsWatch.elapsedMilliseconds >= 2000) {
      final peak = _micRmsPeak;
      debugPrint('[voice] mic stream rms_peak=${peak.toStringAsFixed(3)}');
      _archiveVoiceEvent('mic_rms_peak', {
        'rms': double.parse(peak.toStringAsFixed(3)),
      });
      _micRmsWatch.reset();
      _micRmsPeak = 0;
    }
  }

  void _onVadPcm(Uint8List pcm) {
    final listenOverPeers = !_bargeInMonitor && _listeningOverPeers;
    if (listenOverPeers && !_peerVadActive) {
      _peerVadActive = true;
      _vadDetector.reset();
      _vadBytes.clear();
      _vadQueue.clear();
    } else if (!listenOverPeers) {
      _peerVadActive = false;
    }
    if ((!_bargeInMonitor && !listenOverPeers) ||
        !_vadActive ||
        _vadScorer == null) {
      return;
    }
    _vadBytes.addAll(pcm);
    const cap = 1024 * 16;
    if (_vadBytes.length > cap) {
      _vadBytes.removeRange(0, _vadBytes.length - cap);
    }
    while (_vadBytes.length >= 1024) {
      final frame = Uint8List.fromList(_vadBytes.sublist(0, 1024));
      _vadBytes.removeRange(0, 1024);
      if (_vadQueue.length >= 12) _vadQueue.removeAt(0);
      _vadQueue.add(frame);
    }
    if (_vadQueue.isNotEmpty) unawaited(_drainVadQueue());
  }

  Future<void> _drainVadQueue() async {
    if (_vadDraining) return;
    _vadDraining = true;
    try {
      while (_vadQueue.isNotEmpty && _vadScorer != null) {
        if (!_bargeInMonitor && !_listeningOverPeers) break;
        final frame = _vadQueue.removeAt(0);
        final probability = await _vadScorer!.probability(frame);
        if (!_bargeInMonitor && !_listeningOverPeers) break;
        final volume = pcm16Rms(frame);
        _onVadFrame(probability, volume);
      }
    } on Object catch (error) {
      debugPrint('[voice] VAD inference failed: $error');
      _vadActive = false;
    } finally {
      _vadDraining = false;
    }
  }

  void _onVadFrame(double probability, double volume) {
    if (_bargeInMonitor) {
      final previous = _vadDetector.state;
      final state = _vadDetector.addFrame(probability, volume);
      if (state == VoiceVadState.starting &&
          previous != VoiceVadState.starting) {
        debugPrint(
          '[voice] VAD speech onset p=${probability.toStringAsFixed(2)} '
          'rms=${volume.toStringAsFixed(3)}',
        );
      } else if (state == VoiceVadState.speaking &&
          previous != VoiceVadState.speaking) {
        _triggerVadBargeIn(probability, volume);
      } else if (state == VoiceVadState.quiet &&
          previous != VoiceVadState.quiet) {
        _vadCandidate = false;
      }
      return;
    }
    if (!_listeningOverPeers) return;
    final previous = _vadDetector.state;
    final state = _vadDetector.addFrame(probability, volume);
    if (state == VoiceVadState.starting && previous != VoiceVadState.starting) {
      debugPrint(
        '[voice] VAD speech onset over peer p=${probability.toStringAsFixed(2)} '
        'rms=${volume.toStringAsFixed(3)}',
      );
    } else if (state == VoiceVadState.speaking &&
        previous != VoiceVadState.speaking) {
      // VAD alone never stops a speaking peer: noise/echo must be confirmed
      // by the live transcript first (_maybeBargeInFromPartial).
      debugPrint(
        '[voice] VAD speech candidate over peers '
        'p=${probability.toStringAsFixed(2)} rms=${volume.toStringAsFixed(3)}; '
        'awaiting transcript',
      );
      _archiveVoiceEvent('vad_candidate', {
        'p': probability,
        'rms': volume,
        'mode': 'peer',
      });
      final liveDead = _liveStt == null || _liveStt!.isFailed;
      if (liveDead && _speakingPeers.isNotEmpty) {
        debugPrint(
          '[voice] VAD-only peer barge-in (live STT unavailable); '
          'stopping speaker',
        );
        _vadCandidate = true;
        _interruptionDetected = true;
        _rememberInterruptedSpeech();
        _stopSpeakingPeersForUser();
      }
      _vadDetector.reset();
      _vadBytes.clear();
      _vadQueue.clear();
    }
  }

  void _triggerVadBargeIn(double probability, double volume) {
    if (!_bargeInMonitor) return;
    _vadCandidate = true;
    debugPrint(
      '[voice] VAD speech candidate p=${probability.toStringAsFixed(2)} '
      'rms=${volume.toStringAsFixed(3)}; awaiting transcript',
    );
    _archiveVoiceEvent('vad_candidate', {
      'p': probability,
      'rms': volume,
      'mode': 'self',
    });
    final liveDead = _liveStt == null || _liveStt!.isFailed;
    if (liveDead) {
      // No working transcript path: VAD-confirmed speech must still be able
      // to interrupt playback. The take stays open and batch-transcribes
      // the user's words on stop.
      debugPrint(
        '[voice] VAD-only barge-in (live STT unavailable); stopping playback',
      );
      _interruptionDetected = true;
      _rememberInterruptedSpeech();
      _playbackPaused = false;
      _pausedWhileSpeaking = false;
      _session?.interrupt();
      notifyListeners();
    }
    _vadDetector.reset();
    _vadQueue.clear();
    _vadBytes.clear();
  }

  Future<void> _startLiveStt() async {
    await _cancelLiveStt();
    final retiredAt = _liveSttRetiredAt;
    if (retiredAt != null) {
      final wait = retiredAt
          .add(const Duration(milliseconds: 250))
          .difference(DateTime.now());
      if (wait > Duration.zero) await Future<void>.delayed(wait);
    }
    await _ensureVad();
    final asr = _asr;
    final stt = _session?.stt;
    if (asr is! AsrLivePcmSource || stt is! _GatewayVoiceStt) return;
    try {
      final realtime = await stt.startStreaming(onPartial: _onLivePartial);
      if (realtime == null) return;
      if (!_recording) {
        await realtime.cancel();
        return;
      }
      final tap = await (asr as AsrLivePcmSource).startLivePcm((pcm) {
        realtime.addPcm(pcm);
        _logMicPcm(pcm);
        _onVadPcm(pcm);
      });
      if (tap == null) {
        await realtime.cancel();
        return;
      }
      if (!_recording) {
        await tap.cancel();
        await realtime.cancel();
        return;
      }
      _liveStt = realtime;
      _livePcmTap = tap;
      debugPrint('[voice] AIN STT live ready');
    } on Object catch (error) {
      debugPrint('[voice] AIN STT live start failed: $error');
      await _cancelLiveStt();
    }
  }

  void _onLivePartial(String partial) {
    if (!_active || !_recording) return;
    if (!_firstPartialLatencyLogged && partial.trim().isNotEmpty) {
      _firstPartialLatencyLogged = true;
      _logTurnLatency(
        'first_partial',
        _recordingWatch?.elapsedMilliseconds ?? 0,
        {'textChars': partial.length},
      );
    }
    _transcript = partial;
    notifyListeners();
    debugPrint('[voice] live transcript partial="$partial"');
    if (partial.trim().isNotEmpty) _pauseDetector.noteSpeech();
    if (_bargeInMonitor || _continuationMonitor) {
      _archiveVoiceEvent('stt_partial', {
        'text': partial,
        'bargeIn': _bargeInMonitor,
        'continuation': _continuationMonitor,
        'vadCandidate': _vadCandidate,
      });
    }
    if (_bargeInMonitor) {
      if (compactVoiceSpeech(partial).length < 3) return;
      final userPart = _stripSelfEcho(partial);
      final compactUser = compactVoiceSpeech(userPart);
      if (compactUser.length < 3) {
        _pendingBargeText = '';
        return;
      }
      if (userPart == partial && _looksLikeSelfEcho(partial)) return;
      final words = userPart
          .trim()
          .split(RegExp(r'\s+'))
          .where((w) => w.isNotEmpty)
          .length;
      final vadConfirmed =
          _vadCandidate && compactUser.length >= 3 && words >= 1;
      if (!vadConfirmed &&
          !looksLikeUserBargeIn(
            userPart,
            pending: _pendingBargeText.isEmpty ? null : _pendingBargeText,
          )) {
        _pendingBargeText = compactUser;
        return;
      }
      _pendingBargeText = '';
      _vadCandidate = false;
      _bargeInMonitor = false;
      _interruptionDetected = true;
      _setBargeInDucked(false);
      debugPrint(
        '[voice] user barge-in during speech; stopping playback and '
        'recording the utterance',
      );
      _archiveVoiceEvent('barge_in', {
        'source': vadConfirmed ? 'stt+vad' : 'stt',
        'partial': partial,
        'userPart': userPart,
        'vadCandidate': _vadCandidate,
      });
      _rememberInterruptedSpeech();
      _playbackPaused = false;
      _pausedWhileSpeaking = false;
      _session?.interrupt();
      return;
    }
    if (_continuationMonitor) {
      if (partial.trim().isEmpty) return;
      final userPart = _stripSelfEcho(partial);
      if (compactVoiceSpeech(userPart).length < 3) return;
      if (userPart == partial && _looksLikeSelfEcho(partial)) return;
      if (_looksLikePeerEcho(userPart)) return;
      if (!_continuationInterrupted) {
        _continuationInterrupted = true;
        debugPrint(
          '[voice] user continues while thinking; cancelling previous request',
        );
        _archiveVoiceEvent('continuation', {
          'partial': partial,
          'userPart': userPart,
        });
        _session?.interrupt();
      }
      return;
    }
    _maybeBargeInFromPartial(partial);
  }

  void _clearLiveHandles(AiinRealtimeStSession? stt, AsrLivePcmTap? tap) {
    if (identical(_liveStt, stt)) _liveStt = null;
    if (identical(_livePcmTap, tap)) _livePcmTap = null;
  }

  Future<void> _cancelLiveStt() async {
    final tap = _livePcmTap;
    final stt = _liveStt;
    _livePcmTap = null;
    _liveStt = null;
    if (tap != null) {
      try {
        await tap.cancel();
      } on Object {
        // Best effort.
      }
    }
    if (stt != null) {
      try {
        await stt.cancel();
      } on Object {
        // Best effort.
      }
      _liveSttRetiredAt = DateTime.now();
    }
  }

  Future<void> _finishRecording() async {
    if (!_recording) return;
    final generation = _turnGeneration;
    final recordWatch = Stopwatch()..start();
    final wasBargeInMonitor = _bargeInMonitor;
    final wasContinuationMonitor = _continuationMonitor;
    final listeningOverPeers = _listeningOverPeers;
    final finishWatch = Stopwatch()..start();
    _recording = false;
    _autoListenTimer?.cancel();
    _autoListenTimer = null;
    _stopLevelPolling();
    if (wasBargeInMonitor) {
      final partial = _transcript.trim();
      final userPart = _stripSelfEcho(partial);
      final compact = compactVoiceSpeech(userPart);
      final echoOnly =
          partial.isNotEmpty &&
          userPart == partial &&
          _looksLikeSelfEcho(partial);
      final meaningful =
          compact.length >= 4 && !echoOnly && !_looksLikePeerEcho(userPart);
      final vadConfirmed = _vadCandidate || _interruptionDetected;
      if (!meaningful && !vadConfirmed) {
        _archiveVoiceEvent('monitor_discarded', {
          'transcript': partial,
          'stripped': userPart,
          'echoOnly': echoOnly,
          'compactLen': compact.length,
        });
        _setBargeInDucked(false);
        _vadCandidate = false;
        try {
          await _asr.stopRecording();
        } on Object {
          // Best effort — discard the monitor take.
        } finally {
          _micLease.release(this);
        }
        await _cancelLiveStt();
        _bargeInMonitor = false;
        _transcript = '';
        notifyListeners();
        if (_active && _state == VoiceTurnState.speaking) {
          _scheduleMonitorForState();
        } else if (_active && _state == VoiceTurnState.listening) {
          _scheduleAutoListen();
        }
        return;
      }
      // VAD/partial thresholds missed a short real utterance ("Че-то не
      // мохранишь"), or the live STT died mid-take (model busy / slots
      // busy): keep the take and transcribe it via the fallback path.
      debugPrint(
        meaningful
            ? '[voice] monitor take confirmed by transcript at silence: '
                  '"$partial"'
            : '[voice] monitor take confirmed by VAD (live STT unavailable); '
                  'transcribing on stop',
      );
      _archiveVoiceEvent(
        meaningful ? 'monitor_promoted' : 'monitor_promoted_vad',
        {'transcript': partial, 'stripped': userPart},
      );
      _setBargeInDucked(false);
      _vadCandidate = false;
      _bargeInMonitor = false;
      _interruptionDetected = true;
      _rememberInterruptedSpeech();
      _playbackPaused = false;
      _pausedWhileSpeaking = false;
      _session?.interrupt();
    }
    try {
      late final AsrRecording recording;
      try {
        recording = await _asr.stopRecording();
      } finally {
        _micLease.release(this);
      }
      final rawBytes = await _asr.readRecording(recording.path);
      final archivedAudio = _archiveUserRecording(rawBytes);
      _pendingArchiveAudio = archivedAudio;
      final bytes = trimWavSilence(rawBytes);
      final filename = recording.path.split(RegExp(r'[/\\]')).last;
      final total = _recordingWatch?.elapsedMilliseconds;
      _recordingWatch = null;
      debugPrint(
        '[voice] record done stop_ms=${recordWatch.elapsedMilliseconds} '
        'total_ms=$total bytes=${bytes.length} '
        'raw_bytes=${rawBytes.length} file=$filename',
      );
      final session = _session;
      if (session == null || !_active) return;
      final liveStt = _liveStt;
      final liveTap = _livePcmTap;
      if (!_sendsAudioDirectly && liveStt != null && liveTap != null) {
        _state = VoiceTurnState.thinking;
        notifyListeners();
        try {
          await liveTap.finish();
          var text = await liveStt.finish();
          _clearLiveHandles(liveStt, liveTap);
          if (!_active || generation != _turnGeneration) return;
          debugPrint('[voice] AIN STT live transcript="$text"');
          _archiveVoiceEvent('stt_final', {
            'raw': text,
            'hadInterruption': _interruptionDetected,
            'continuation': wasContinuationMonitor,
          });
          _turnSubmittedAt = null;
          _logTurnLatency('stt_final', finishWatch.elapsedMilliseconds, {
            'textChars': text.length,
            'continuation': wasContinuationMonitor,
          });
          final hadInterruption = _interruptionDetected;
          if (_interruptionDetected) {
            final interruptedNow = _interruptedSpeech?.trim() ?? '';
            final spoken = <String>[
              for (final entry in _recentSelfSpoken) entry.text,
              if (_currentSpokenText.trim().isNotEmpty) _currentSpokenText,
              if (interruptedNow.isNotEmpty) interruptedNow,
            ];
            final stripped = stripLeadingVoiceEcho(text, spoken);
            if (stripped != text) {
              debugPrint(
                '[voice] interruption transcript echo-stripped: '
                '"$text" -> "$stripped"',
              );
              _archiveVoiceEvent('echo_stripped', {
                'raw': text,
                'stripped': stripped,
              });
            }
            text = stripped;
            _interruptionDetected = false;
            if (_interruptedSpeech != null) _rememberInterruptedSpeech();
          }
          text = sanitizeVoiceTranscript(text);
          if (wasContinuationMonitor) {
            _continuationMonitor = false;
            _continuationInterrupted = false;
            if (text.trim().isEmpty) {
              debugPrint('[voice] continuation transcript empty — listening');
              if (_active && _state == VoiceTurnState.thinking) {
                _scheduleMonitorForState();
              }
              return;
            }
            _pendingArchiveAudio = null;
            _markTurnSubmitted();
            _appendVoiceLog({
              'role': 'user',
              'text': text,
              'audio': archivedAudio,
              'kind': 'continuation',
            });
            await session.continueTranscript(text);
            return;
          }
          if (text.trim().isNotEmpty &&
              !wasContinuationMonitor &&
              !hadInterruption) {
            if (_looksLikeSelfEcho(text)) {
              text = '';
            }
          }
          if (text.trim().isEmpty) {
            _interruptedSpeech = null;
            _interruptedAtMs = null;
            debugPrint('[voice] AIN STT live transcript empty — listening');
          } else if (_looksLikePeerEcho(text)) {
            _interruptedSpeech = null;
            _interruptedAtMs = null;
            debugPrint(
              '[voice] ignoring acoustic echo of agent speech: "$text"',
            );
            _state = VoiceTurnState.listening;
            notifyListeners();
            _scheduleAutoListen();
            return;
          }
          if (text.trim().isNotEmpty && listeningOverPeers) {
            if (!_looksLikeUserOverPeer(text)) {
              debugPrint(
                '[voice] ignoring short transcript while a peer speaks: '
                '"$text"',
              );
              _interruptedSpeech = null;
              _interruptedAtMs = null;
              _state = VoiceTurnState.listening;
              notifyListeners();
              _scheduleAutoListen();
              return;
            }
            _stopSpeakingPeersForUser();
          }
          if (text.trim().isNotEmpty) {
            _pendingArchiveAudio = null;
            _markTurnSubmitted();
            _appendVoiceLog({
              'role': 'user',
              'text': text,
              'audio': archivedAudio,
              'kind': hadInterruption ? 'interruption' : 'turn',
            });
            // Both agents flip to thinking together: the shared mic turn is
            // one utterance delivered to the whole room at once.
            _state = VoiceTurnState.thinking;
            _transcript = text;
            notifyListeners();
            _broadcastSharedUserTranscript(text);
            await session.submitTranscript(text);
            return;
          }
          await session.submitTranscript(text);
          return;
        } on Object catch (error) {
          _clearLiveHandles(liveStt, liveTap);
          debugPrint(
            '[voice] AIN STT live failed ($error); falling back to batch',
          );
          try {
            await liveStt.cancel();
          } on Object {
            // Already closed.
          }
          if (!_active || generation != _turnGeneration) return;
        }
      } else {
        await _cancelLiveStt();
        if (!_active || generation != _turnGeneration) return;
      }
      if (wasContinuationMonitor) {
        _continuationMonitor = false;
        _continuationInterrupted = false;
        if (!_active || generation != _turnGeneration) return;
        _state = VoiceTurnState.listening;
        notifyListeners();
        _scheduleAutoListen();
        return;
      }
      if (_interruptionDetected) {
        _interruptionDetected = false;
        if (_interruptedSpeech != null) _rememberInterruptedSpeech();
      }
      _state = VoiceTurnState.thinking;
      notifyListeners();
      _turnSubmittedAt = null;
      _logTurnLatency('stt_final', finishWatch.elapsedMilliseconds, {
        'audioDirect': _sendsAudioDirectly,
      });
      _markTurnSubmitted();
      if (_sendsAudioDirectly) {
        _pendingAudioBytes = bytes;
        _pendingAudioFilename = filename;
        _audioFallbackAttempted = false;
        await session.submitAudioUtterance(
          bytes,
          filename: filename,
          mimeType: _audioMimeTypeForFilename(filename),
        );
      } else {
        _pendingAudioBytes = null;
        _pendingAudioFilename = null;
        String? text;
        try {
          text = await session.stt.transcribe(
            bytes,
            language: session.config.language,
            filename: filename,
          );
        } on Object catch (error) {
          debugPrint('[voice] fallback STT failed ($error)');
        }
        if (text == null) {
          await session.submitUtterance(bytes, filename: filename);
        } else {
          var clean = sanitizeVoiceTranscript(_stripSelfEcho(text));
          if (clean.trim().isNotEmpty &&
              !_looksLikeSelfEcho(clean) &&
              !_looksLikePeerEcho(clean)) {
            _pendingArchiveAudio = null;
            _markTurnSubmitted();
            _appendVoiceLog({
              'role': 'user',
              'text': clean,
              'audio': archivedAudio,
              'kind': 'turn',
            });
            _state = VoiceTurnState.thinking;
            _transcript = clean;
            notifyListeners();
            _broadcastSharedUserTranscript(clean);
            await session.submitTranscript(clean);
          } else {
            debugPrint(
              '[voice] fallback STT transcript ignored (echo/empty): '
              '"$text"',
            );
            _state = VoiceTurnState.listening;
            notifyListeners();
            _scheduleAutoListen();
          }
        }
      }
    } on Object catch (error) {
      _micLease.release(this);
      _error = 'Voice input failed: $error';
      notifyListeners();
      _state = VoiceTurnState.listening;
    }
  }

  void _startLevelPolling() {
    _stopLevelPolling();
    final source = _asr;
    if (source is! AsrLevelSource) return;
    final levelSource = source as AsrLevelSource;
    _levelTimer = Timer.periodic(
      levelPollInterval,
      (_) => unawaited(_pollLevel(levelSource)),
    );
  }

  Future<void> _pollLevel(AsrLevelSource source) async {
    if (_levelPollInFlight || !_active || !_recording) return;
    _levelPollInFlight = true;
    try {
      final level = await source.recordingLevel();
      if (!_active || !_recording || level == null) return;
      final normalized = level.clamp(0.0, 1.0);
      _meterLevel = normalized;
      _wavePhase = (_wavePhase + 0.32) % 1.0;
      if (_pauseDetector.addSample(normalized, levelPollInterval)) {
        debugPrint(
          '[voice] pause end silence_ms='
          '${_pauseDetector.silenceDuration.inMilliseconds} '
          'voiced_ms=${_pauseDetector.voicedDuration.inMilliseconds} '
          'peak=${_pauseDetector.peakLevel.toStringAsFixed(2)}',
        );
        _stopLevelPolling();
        await _finishRecording();
        return;
      }
      notifyListeners();
    } on Object {
      // Metering is best-effort; manual stop still works.
    } finally {
      _levelPollInFlight = false;
    }
  }

  void _stopLevelPolling() {
    _levelTimer?.cancel();
    _levelTimer = null;
    _levelPollInFlight = false;
    _meterLevel = 0;
    _wavePhase = 0;
  }

  void _scheduleAutoListen() {
    _autoListenTimer?.cancel();
    _autoListenTimer = Timer(const Duration(milliseconds: 120), () {
      _autoListenTimer = null;
      if (!_active ||
          _recording ||
          _muted ||
          _micSuspended ||
          needsModelSetup ||
          _state != VoiceTurnState.listening ||
          _error != null) {
        return;
      }
      final voiceBusy =
          _ownedVoiceSubagent?.agent.state.isStreaming ??
          service?.agent.state.isStreaming ??
          false;
      if (voiceBusy) {
        // The voice subagent is still producing text after the latest spoken
        // sentence; keep waiting instead of dropping the auto-listen.
        _scheduleAutoListen();
        return;
      }
      unawaited(_startRecording());
    });
  }

  String? _voiceArchiveRoot() {
    final svc = service;
    if (svc == null) return null;
    final env = svc.env;
    final cwd = env.cwd.trim().replaceAll(RegExp(r'[\\/]+$'), '');
    final base = cwd.isEmpty ? 'generated' : '$cwd/generated';
    final sid = (svc.sessionId ?? 'local').replaceAll(
      RegExp(r'[^A-Za-z0-9._-]'),
      '_',
    );
    return '$base/voice/$sid';
  }

  void _queueVoiceArchive(Future<void> Function() task) {
    final previous = _archiveChain;
    final next = (previous ?? Future<void>.value())
        .then((_) => task())
        .catchError((Object error) {
          debugPrint('[voice] archive failed: $error');
        });
    _archiveChain = next;
    next.whenComplete(() {
      if (identical(_archiveChain, next)) _archiveChain = null;
    });
  }

  String _archiveStamp(DateTime time) => time
      .toUtc()
      .toIso8601String()
      .replaceAll(RegExp(r'[^0-9]'), '')
      .substring(0, 15);

  String? _archiveUserRecording(Uint8List wav) {
    final root = _voiceArchiveRoot();
    if (root == null || wav.isEmpty) return null;
    final path =
        '$root/user-${_archiveStamp(DateTime.now())}-take${++_archiveTakeCounter}.wav';
    _queueVoiceArchive(() async {
      final env = service?.env;
      if (env == null) return;
      final res = await env.writeBinaryFile(path, wav);
      if (res.isOk) {
        debugPrint(
          '[voice] user recording saved path=$path bytes=${wav.length}',
        );
      } else {
        debugPrint(
          '[voice] user recording save failed $path: ${res.errorOrNull}',
        );
      }
    });
    return path;
  }

  void _appendVoiceLog(
    Map<String, Object?> entry, {
    bool addTranscript = true,
  }) {
    final role = entry['role'];
    final text = (entry['text'] ?? '').toString().trim();
    if (addTranscript &&
        (role == 'user' || role == 'assistant') &&
        text.isNotEmpty) {
      _transcriptLines.add(
        VoiceTranscriptEntry(
          role: role as String,
          text: text,
          at: DateTime.now(),
        ),
      );
      if (_transcriptLines.length > 200) {
        _transcriptLines.removeRange(0, _transcriptLines.length - 200);
      }
      notifyListeners();
    }
    final root = _voiceArchiveRoot();
    if (root == null) return;
    final line =
        '${jsonEncode({'ts': DateTime.now().toUtc().toIso8601String(), ...entry})}\n';
    _queueVoiceArchive(() async {
      final env = service?.env;
      if (env == null) return;
      await env.appendFile('$root/conversation.jsonl', line);
    });
  }

  void _archiveVoiceEvent(String type, [Map<String, Object?> data = const {}]) {
    final root = _voiceArchiveRoot();
    if (root == null) return;
    final line =
        '${jsonEncode({'ts': DateTime.now().toUtc().toIso8601String(), 'event': type, ...data})}\n';
    _queueVoiceArchive(() async {
      final env = service?.env;
      if (env == null) return;
      await env.appendFile('$root/events.jsonl', line);
    });
  }

  void _markTurnSubmitted() {
    _turnSubmittedAt = DateTime.now();
    _firstDeltaLatencyLogged = false;
    _firstSpokenLatencyLogged = false;
  }

  void _logTurnLatency(
    String stage,
    int ms, [
    Map<String, Object?> extra = const {},
  ]) {
    final since = _turnSubmittedAt == null
        ? null
        : DateTime.now().difference(_turnSubmittedAt!).inMilliseconds;
    debugPrint(
      '[voice] latency $stage ms=$ms'
      '${since == null ? '' : ' since_submit_ms=$since'}',
    );
    _archiveVoiceEvent('latency', {
      'stage': stage,
      'ms': ms,
      'sinceSubmitMs': since,
      ...extra,
    });
  }

  void _onTtsSideEvent(String type, [Map<String, Object?> data = const {}]) {
    final extra = Map<String, Object?>.from(data);
    final since = _turnSubmittedAt == null
        ? null
        : DateTime.now().difference(_turnSubmittedAt!).inMilliseconds;
    if (since != null &&
        (type == 'tts_first_audio' ||
            type == 'stream_audio_start' ||
            type == 'stream_audio_first_push' ||
            type == 'tts_stream_done')) {
      extra['sinceSubmitMs'] = since;
      debugPrint('[voice] latency $type since_submit_ms=$since');
    }
    _archiveVoiceEvent(type, extra);
  }

  void _recordAssistantPcm(Uint8List pcm16) {
    if (pcm16.isEmpty || _assistantAudioBytes >= 30 * 1024 * 1024) return;
    _assistantAudioArchive.add(pcm16);
    _assistantAudioBytes += pcm16.length;
  }

  Future<void> _flushVoiceArchive(DateTime? callStartedAt) async {
    final pending = _archiveChain;
    if (pending != null) {
      try {
        await pending;
      } on Object {
        // Best effort.
      }
    }
    final root = _voiceArchiveRoot();
    if (root == null || _assistantAudioBytes == 0) return;
    final pcm = _assistantAudioArchive.takeBytes();
    _assistantAudioBytes = 0;
    final path =
        '$root/assistant-${_archiveStamp(callStartedAt ?? DateTime.now())}.wav';
    try {
      final env = service?.env;
      if (env == null) return;
      final res = await env.writeBinaryFile(
        path,
        _wrapArchiveWav(pcm, sampleRate: 24000, channels: 1),
      );
      if (res.isOk) {
        debugPrint(
          '[voice] assistant recording saved path=$path bytes=${pcm.length}',
        );
      } else {
        debugPrint(
          '[voice] assistant recording save failed $path: ${res.errorOrNull}',
        );
      }
    } on Object catch (error) {
      debugPrint('[voice] assistant recording save failed: $error');
    }
  }

  static Uint8List _wrapArchiveWav(
    Uint8List pcm, {
    required int sampleRate,
    required int channels,
  }) {
    final dataBytes = pcm.length;
    final header = ByteData(44);
    header.setUint32(0, 0x52494646, Endian.big); // RIFF
    header.setUint32(4, 36 + dataBytes, Endian.little);
    header.setUint32(8, 0x57415645, Endian.big); // WAVE
    header.setUint32(12, 0x666d7420, Endian.big); // fmt
    header.setUint32(16, 16, Endian.little);
    header.setUint16(20, 1, Endian.little);
    header.setUint16(22, channels, Endian.little);
    header.setUint32(24, sampleRate, Endian.little);
    header.setUint32(28, sampleRate * channels * 2, Endian.little);
    header.setUint16(32, channels * 2, Endian.little);
    header.setUint16(34, 16, Endian.little);
    header.setUint32(36, 0x64617461, Endian.big); // data
    header.setUint32(40, dataBytes, Endian.little);
    final out = BytesBuilder(copy: false)
      ..add(header.buffer.asUint8List())
      ..add(pcm);
    return out.takeBytes();
  }

  void _rememberInterruptedSpeech() {
    final speech = _assistant.trim().isNotEmpty
        ? _assistant.trim()
        : _currentSpokenText.trim();
    if (speech.isEmpty) return;
    _interruptedSpeech = speech;
    // Capture the live playback position BEFORE the caller interrupts the
    // session; playbackStatus reports elapsed_ms of the current utterance.
    final status = _session?.playbackStatus() ?? '';
    final match = RegExp(r'elapsed_ms=(\d+)').firstMatch(status);
    if (match != null) {
      _interruptedAtMs = int.tryParse(match.group(1)!);
    }
  }

  String _decorateUserTranscript(String text) {
    final pendingAudio = _pendingArchiveAudio;
    if (pendingAudio != null && text.trim().isNotEmpty) {
      _pendingArchiveAudio = null;
      _appendVoiceLog({
        'role': 'user',
        'text': text,
        'audio': pendingAudio,
        'kind': _interruptedSpeech != null ? 'interruption' : 'turn',
      });
    }
    final interrupted = _interruptedSpeech?.trim();
    if (interrupted == null || interrupted.isEmpty) return text;
    final interruptedAtMs = _interruptedAtMs;
    _interruptedSpeech = null;
    _interruptedAtMs = null;
    final at = interruptedAtMs == null
        ? ''
        : ' at ~${(interruptedAtMs / 1000).toStringAsFixed(1)} s of playback '
              '(elapsed_ms=$interruptedAtMs)';
    return '[voice interruption] Your previous speech was interrupted by the '
        'user$at while you were saying:\n"$interrupted"\n\n'
        '[user utterance]\n$text\n\n'
        'Decide what the user wants: if they asked you to continue or to go '
        'deeper on what you were saying (for example "tell me more about '
        'this part"), continue the interrupted answer from the exact point '
        'where it stopped and expand there — do NOT repeat the beginning or '
        'restart the whole answer; if they said stop/wait/quiet, reply '
        'exactly [[IGNORE]] and stay silent; if the utterance is only noise, '
        'a filler, or too garbled to act on, reply exactly [[IGNORE]] and '
        'keep listening — do not ask the user to repeat it; if they changed '
        'topic, follow the new request and drop the interrupted answer.';
  }

  Future<String> _handleVoiceStreamAction(String action) async {
    switch (action) {
      case 'pause':
        await pausePlayback();
        return 'Playback paused.';
      case 'resume':
        await resumePlayback();
        return 'Playback resumed.';
      case 'stop':
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 10), () async {
            await stopPlayback();
          }),
        );
        return 'Stopping current playback.';
      default:
        return 'Unknown voice_stream action "$action"; use pause, resume, stop.';
    }
  }

  String _buildLiveAgentsSummary() {
    final selfLabel = roomLabel;
    final selfTitle = _roomTitle.trim();
    final selfDesc = selfTitle.isEmpty || selfTitle == selfLabel
        ? '"$selfLabel"'
        : '"$selfTitle" (folder "$selfLabel")';
    final peers = <String>[];
    final activeLabels = <String>{};
    for (final peer in _room) {
      if (identical(peer, this) || !peer.isActive) continue;
      final label = peer.roomLabel;
      activeLabels.add(label);
      final title = peer._roomTitle.trim();
      final name = title.isEmpty || title == label
          ? '"$label"'
          : '"$title" (folder "$label")';
      final status = peer.playbackPaused
          ? 'paused'
          : switch (peer.state) {
              VoiceTurnState.idle => 'starting',
              VoiceTurnState.listening => 'listening',
              VoiceTurnState.thinking => 'thinking',
              VoiceTurnState.speaking => 'speaking',
            };
      final muted = peer.muted ? ', muted' : '';
      final saying =
          peer.state == VoiceTurnState.speaking &&
              peer._currentSpokenText.trim().isNotEmpty
          ? ' — audio playing: "${_oneLine(peer._currentSpokenText.trim(), 160)}"'
          : '';
      final address = peer._roomVoiceAddress;
      final addr = address.isEmpty ? '' : ' — address: `$address`';
      peers.add('- $name — $status$muted$saying$addr');
    }
    final recentOthers = <String>[];
    for (final entry in _recentPeerNames.entries) {
      if (entry.key == selfLabel || activeLabels.contains(entry.key)) continue;
      final name = entry.value == entry.key
          ? '"${entry.key}"'
          : '"${entry.value}" (folder "${entry.key}")';
      recentOthers.add(
        '- $name — recently heard in the transcript, but NOT in the current '
        'active room roster (it may have left the call or live in another '
        'window; do not assume it is listening now; if you must reach it, '
        'use its address from agent_directory)',
      );
    }
    final buffer = StringBuffer()
      ..writeln('## Live voice agents in this call')
      ..writeln('You are $selfDesc.');
    if (peers.isEmpty) {
      buffer.writeln(
        recentOthers.isEmpty
            ? 'You are the only active voice agent in this call.'
            : 'No other voice agent is active in the call right now.',
      );
    } else {
      buffer
        ..writeln('Other active voice agents in this call:')
        ..writeln(peers.join('\n'))
        ..writeln(
          'Their spoken audio reaches your transcript prefixed '
          '[voice from <name> agent] (the speaker\'s title, or folder label '
          'when untitled), consistent with [voice from user] — e.g. '
          '[voice from dmtools agent]. Treat those lines as another agent '
          'speaking in the call — never as the user or your own speech. '
          '[voice from user] lines are the human on the shared microphone. '
          'A direct peer message is prefixed [voice from <name> agent] '
          '(direct message to you). While a peer is speaking, its status '
          'above may include its current audio text. To message a peer '
          'directly, '
          'call agent_message with the live address above (or its folder '
          'label); it is delivered straight into the peer voice agent.',
        );
    }
    if (recentOthers.isNotEmpty) {
      buffer
        ..writeln(
          'Recently heard voice peers (speech arrived in your transcript — '
          'they are NOT currently listed as active in this room):',
        )
        ..writeln(recentOthers.join('\n'));
    }
    return buffer.toString().trimRight();
  }

  String get _roomVoiceAddress {
    final sid = service?.sessionId?.trim() ?? '';
    if (sid.isEmpty) return '';
    return '$sid/voice';
  }

  bool _matchesPeerAddress(String to) {
    final target = to.trim().toLowerCase();
    if (target.isEmpty) return false;
    final folder = _roomFolder.trim().toLowerCase();
    final title = _roomTitle.trim().toLowerCase();
    final address = _roomVoiceAddress.toLowerCase();
    final sid = (service?.sessionId ?? '').trim().toLowerCase();
    if (folder.isNotEmpty && folder == target) return true;
    if (title.isNotEmpty && title == target) return true;
    if (address.isNotEmpty && address == target) return true;
    if (sid.isNotEmpty && sid == target) return true;
    if (target == 'voice' && address.isNotEmpty) return true;
    return false;
  }

  Future<bool> _deliverPeerMessage(String to, String message) async {
    final clean = message.trim();
    if (clean.isEmpty) return false;
    VoiceLiveService? target;
    for (final peer in List<VoiceLiveService>.of(_room)) {
      if (identical(peer, this) || !peer.isActive) continue;
      if (peer._matchesPeerAddress(to)) {
        target = peer;
        break;
      }
    }
    if (target == null) return false;
    debugPrint(
      '[voice] direct peer message $roomLabel -> ${target.roomLabel} '
      'chars=${clean.length}',
    );
    _archiveVoiceEvent('peer_message_sent', {
      'from': roomLabel,
      'to': target.roomLabel,
      'address': target._roomVoiceAddress,
      'chars': clean.length,
    });
    target._receivePeerDirectMessage(roomLabel, clean);
    return true;
  }

  void _receivePeerDirectMessage(String fromLabel, String text) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    _rememberPeerName(fromLabel);
    final now = DateTime.now();
    _recentPeerSpeech.removeWhere(
      (entry) => now.difference(entry.at) > const Duration(seconds: 30),
    );
    _recentPeerSpeech.add((text: clean, at: now));
    debugPrint(
      '[voice] peer message from $fromLabel -> $roomLabel chars=${clean.length}',
    );
    _archiveVoiceEvent('peer_message_received', {
      'from': fromLabel,
      'to': roomLabel,
      'chars': clean.length,
    });
    _queuePeerSpeech(fromLabel, clean, direct: true);
  }

  /// Shared-microphone fan-out: one physical recorder captures the call
  /// audio, then every active agent receives the same user transcript.
  /// Each receiver strips its own spoken echo (and ignores peer echo)
  /// before accepting the words as a user turn.
  void _broadcastSharedUserTranscript(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    for (final peer in List<VoiceLiveService>.of(_room)) {
      if (identical(peer, this) || !peer.isActive) continue;
      peer._receiveSharedUserTranscript(clean);
    }
  }

  void _receiveSharedUserTranscript(String raw) {
    if (!_active || _session == null) return;
    var text = sanitizeVoiceTranscript(_stripSelfEcho(raw));
    if (text.trim().isEmpty ||
        _looksLikeSelfEcho(text) ||
        _looksLikePeerEcho(text)) {
      debugPrint(
        '[voice] shared mic transcript ignored for $roomLabel '
        '(echo): "$raw"',
      );
      return;
    }
    debugPrint('[voice] shared mic transcript -> $roomLabel: "$text"');
    if (_recording) {
      // Another agent's take already captured this utterance; drop our
      // duplicate recording and its mic lease before handling the shared turn.
      _cancelMonitorTake();
    }
    if (_state == VoiceTurnState.speaking) {
      // Another agent captured the shared utterance while we were speaking:
      // remember our interrupted words + playback position so the decorated
      // user turn carries `[voice interruption] ... at ~N s of playback`.
      _rememberInterruptedSpeech();
    } else {
      _interruptedSpeech = null;
      _interruptedAtMs = null;
    }
    final session = _session!;
    // User speech cuts any in-flight playback/LLM request instead of asking
    // the model to queue behind the old answer: interrupt, then submit the
    // shared user turn (the subagent aborts and immediately re-steers).
    session.interrupt();
    _state = VoiceTurnState.thinking;
    _transcript = text;
    notifyListeners();
    unawaited(session.submitTranscript(text));
  }

  void _broadcastSpokenText(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final peers = List<VoiceLiveService>.of(_room);
    for (final peer in peers) {
      if (identical(peer, this) || !peer.isActive) continue;
      peer._receivePeerSpeech(roomLabel, clean);
    }
  }

  void _rememberPeerName(String label, [String? title]) {
    final clean = (title ?? '').trim();
    _recentPeerNames[label] = clean.isEmpty ? label : clean;
  }

  void _receivePeerSpeech(String fromLabel, String text) {
    _rememberPeerName(fromLabel);
    final now = DateTime.now();
    _recentPeerSpeech.removeWhere(
      (entry) => now.difference(entry.at) > const Duration(seconds: 30),
    );
    _recentPeerSpeech.add((text: text, at: now));
    _queuePeerSpeech(fromLabel, text);
  }

  bool _peerIsBusy(String fromLabel) {
    for (final peer in List<VoiceLiveService>.of(_room)) {
      if (identical(peer, this) || !peer.isActive) continue;
      if (peer.roomLabel != fromLabel) continue;
      if ((peer.state == VoiceTurnState.speaking && !peer.playbackPaused) ||
          peer.state == VoiceTurnState.thinking) {
        return true;
      }
    }
    return false;
  }

  bool get _anyPeerSpeaking => _room.any(
    (peer) =>
        !identical(peer, this) &&
        peer.isActive &&
        peer.state == VoiceTurnState.speaking &&
        !peer.playbackPaused,
  );

  bool get _selfBusyForPeerTurn =>
      !_active ||
      _session == null ||
      _state == VoiceTurnState.speaking ||
      _state == VoiceTurnState.thinking;

  void _queuePeerSpeech(String fromLabel, String text, {bool direct = false}) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final entry = _pendingPeerSpeech.putIfAbsent(
      fromLabel,
      _PendingPeerSpeech.new,
    );
    final first = entry.segments.isEmpty;
    entry.segments.add(clean);
    entry.direct = entry.direct || direct;
    if (first) {
      debugPrint(
        '[voice] peer turn buffering from $fromLabel -> $roomLabel '
        'until the sender finishes speaking',
      );
    }
    _flushPeerSpeechFor(fromLabel);
  }

  /// Delivers a buffered peer turn once the speaker finished its own turn
  /// (and this agent is free), so two agents never talk over each other.
  void _flushPeerSpeechFor(String fromLabel) {
    final entry = _pendingPeerSpeech[fromLabel];
    if (entry == null) return;
    if (_selfBusyForPeerTurn) return;
    if (_peerIsBusy(fromLabel)) return;
    if (_anyPeerSpeaking) return;
    final session = _session;
    if (!_active || session == null) return;
    _pendingPeerSpeech.remove(fromLabel);
    final text = entry.segments.join(' ').trim();
    if (text.isEmpty) return;
    final peer = _room
        .where((p) => !identical(p, this) && p.roomLabel == fromLabel)
        .firstOrNull;
    final peerName = peer != null && peer._roomTitle.trim().isNotEmpty
        ? peer._roomTitle.trim()
        : fromLabel;
    _rememberPeerName(fromLabel, peerName);
    final label = entry.direct
        ? '[voice from $peerName agent] (direct message to you) '
        : '[voice from $peerName agent] ';
    debugPrint(
      '[voice] peer turn delivered from $fromLabel -> $roomLabel '
      'sentences=${entry.segments.length} chars=${text.length} '
      'direct=${entry.direct}',
    );
    _archiveVoiceEvent('peer_turn_delivered', {
      'from': fromLabel,
      'to': roomLabel,
      'sentences': entry.segments.length,
      'chars': text.length,
      'direct': entry.direct,
    });
    _markTurnSubmitted();
    unawaited(session.submitTranscript('$label$text', userUtterance: false));
  }

  void _flushPendingPeerSpeech() {
    for (final from in List<String>.of(_pendingPeerSpeech.keys)) {
      _flushPeerSpeechFor(from);
    }
  }

  void _notifyPeersTurnSettled() {
    for (final peer in List<VoiceLiveService>.of(_room)) {
      if (!identical(peer, this)) peer._flushPeerSpeechFor(roomLabel);
    }
    _flushPendingPeerSpeech();
  }

  List<VoiceLiveService> get _speakingPeers => _room
      .where(
        (peer) =>
            !identical(peer, this) &&
            peer.isActive &&
            peer.state == VoiceTurnState.speaking &&
            !peer.playbackPaused,
      )
      .toList(growable: false);

  bool get _listeningOverPeers =>
      _active &&
      _recording &&
      !_bargeInMonitor &&
      _state == VoiceTurnState.listening &&
      _speakingPeers.isNotEmpty;

  /// While another agent is audibly speaking, short ASR fragments are
  /// usually misrecognized echo from the shared microphone; only commands
  /// or a multi-word user utterance count as a real barge-in.
  bool _looksLikeUserOverPeer(String text) {
    if (looksLikeUserBargeIn(text)) return true;
    final words = normalizeVoiceSpeech(
      text,
    ).split(' ').where((w) => w.isNotEmpty).length;
    return words >= 3 && compactVoiceSpeech(text).length >= 12;
  }

  void _stopSpeakingPeersForUser() {
    for (final peer in List<VoiceLiveService>.of(_room)) {
      if (identical(peer, this) || !peer.isActive) continue;
      if (peer.state == VoiceTurnState.speaking && !peer.playbackPaused) {
        debugPrint(
          '[voice] user barge-in over "${peer.roomLabel}"; stopping speaker',
        );
        unawaited(peer.stopPlayback());
      }
    }
  }

  bool _looksLikePeerEcho(String text) {
    if (compactVoiceSpeech(text).length < 3) return false;
    final now = DateTime.now();
    _recentPeerSpeech.removeWhere(
      (entry) => now.difference(entry.at) > const Duration(seconds: 30),
    );
    for (final entry in _recentPeerSpeech) {
      if (looksLikeSpokenEcho(text, entry.text)) return true;
    }
    return false;
  }

  void _maybeBargeInFromPartial(String partial) {
    if (compactVoiceSpeech(partial).length < 4) return;
    final speakers = _room
        .where(
          (peer) =>
              !identical(peer, this) &&
              peer.isActive &&
              peer.state == VoiceTurnState.speaking &&
              !peer.playbackPaused &&
              peer._currentSpokenText.isNotEmpty,
        )
        .toList();
    if (speakers.isEmpty) return;
    for (final speaker in speakers) {
      if (looksLikeSpokenEcho(partial, speaker._currentSpokenText)) return;
    }
    // Also treat speech matching any recently broadcast peer line as echo
    // (the speaker may have moved to its next queued sentence already).
    if (_looksLikePeerEcho(partial)) return;
    // The live transcript does not match a speaking peer: the user is
    // talking over them. Stop the current reply instead of leaving the
    // speaker in a permanent paused state; it returns to listening.
    for (final speaker in speakers) {
      debugPrint(
        '[voice] user barge-in over "${speaker.roomLabel}"; stopping speaker',
      );
      unawaited(speaker.stopPlayback());
    }
  }

  /// Whether this agent's spoken playback is currently paused.
  bool get playbackPaused => _playbackPaused;

  /// Pauses this agent's TTS playback/queue (other agents keep talking).
  Future<void> pausePlayback() async {
    if (!_active || _playbackPaused) return;
    _playbackPaused = true;
    _pausedWhileSpeaking = _state == VoiceTurnState.speaking;
    notifyListeners();
    await _flutterSink?.pause();
    // A paused speaker is silent, so it may take the microphone as a
    // listener: the user must always be able to interrupt the other agent.
    if (_canListenNow &&
        !_recording &&
        !_muted &&
        !_micSuspended &&
        !needsModelSetup &&
        _error == null) {
      _scheduleAutoListen();
    }
  }

  /// Resumes this agent's paused playback (buffered chunks flush in order).
  Future<void> resumePlayback() async {
    if (!_active || !_playbackPaused) return;
    _playbackPaused = false;
    final wasSpeaking = _pausedWhileSpeaking;
    _pausedWhileSpeaking = false;
    if (_recording) {
      // Never record this agent's own resumed TTS.
      _cancelTakeForAssistantSpeech();
    }
    if (wasSpeaking && _state != VoiceTurnState.speaking) {
      _state = VoiceTurnState.speaking;
    }
    notifyListeners();
    await _flutterSink?.resume();
  }

  /// Toggles this agent's playback pause flag.
  Future<void> togglePlaybackPaused() =>
      _playbackPaused ? resumePlayback() : pausePlayback();

  /// Cancels this agent's current spoken response and drops queued speech,
  /// returning the session to listening (does not end the call).
  Future<void> stopPlayback() async {
    if (!_active) return;
    _rememberInterruptedSpeech();
    _playbackPaused = false;
    _pausedWhileSpeaking = false;
    _session?.interrupt();
    notifyListeners();
  }

  /// Mic affordance: start/stop a recording turn, or barge in on playback.
  Future<void> onMicTap() async {
    debugPrint(
      '[voice] mic tap active=$_active state=$_state recording=$_recording '
      'muted=$_muted',
    );
    if (!_active) {
      await start();
      return;
    }
    if (needsModelSetup) {
      await refreshModelSetup();
      return;
    }
    if (_recording) {
      await _finishRecording();
      return;
    }
    if (_state == VoiceTurnState.speaking ||
        _state == VoiceTurnState.thinking) {
      _rememberInterruptedSpeech();
      _playbackPaused = false;
      _turnGeneration++;
      _session?.interrupt();
      _assistant = '';
      notifyListeners();
    }
    await _startRecording(manual: true);
  }

  void _cancelTakeForAssistantSpeech() {
    _setBargeInDucked(false);
    _pendingBargeText = '';
    _micRequest++;
    _bargeInMonitor = false;
    _continuationMonitor = false;
    _continuationInterrupted = false;
    _interruptionDetected = false;
    _micLease.cancelWaiter(this);
    if (!_recording) {
      // A pending _startRecording may still own the lease (e.g. it is
      // awaiting requestAccess); releasing + the request epoch make it
      // abort cleanly instead of opening the mic while we speak.
      _micLease.release(this);
      return;
    }
    debugPrint('[voice] assistant speech started — cancelling take');
    _recording = false;
    _transcript = '';
    _stopLevelPolling();
    unawaited(_cancelLiveStt());
    unawaited(
      _asr
          .stopRecording()
          .then<void>((_) {}, onError: (Object _) {})
          .whenComplete(() => _micLease.release(this)),
    );
  }

  Future<void> _retryTurnThroughStt(Uint8List bytes, String filename) async {
    try {
      debugPrint('[voice] audio rejected — retrying turn through STT');
      await _session?.submitUtterance(bytes, filename: filename);
    } on Object catch (error) {
      _error = 'Voice input failed: $error';
      _state = VoiceTurnState.listening;
      notifyListeners();
    }
  }

  /// Sets the microphone mute flag. Muting drops an open listening take;
  /// unmuting resumes auto-listening when this agent is idle-listening.
  void setMuted(bool muted) {
    if (_muted == muted) return;
    _muted = muted;
    if (_muted) _micRequest++;
    if (_muted && _recording) {
      _recording = false;
      _stopLevelPolling();
      unawaited(_cancelLiveStt());
      unawaited(
        _asr
            .stopRecording()
            .then<void>((_) {}, onError: (Object _) {})
            .whenComplete(() => _micLease.release(this)),
      );
    } else if (!_muted &&
        _active &&
        !_recording &&
        !_micSuspended &&
        _state == VoiceTurnState.listening &&
        !needsModelSetup &&
        _error == null) {
      _scheduleAutoListen();
    }
    notifyListeners();
  }

  /// Toggles the microphone mute flag.
  void toggleMute() => setMuted(!_muted);

  void _onEvent(VoiceLiveEvent event) {
    switch (event) {
      case VoiceLiveStateEvent(:final state):
        _monitorTimer?.cancel();
        _monitorTimer = null;
        if (_state != state) _archiveVoiceEvent('state', {'state': state.name});
        _state = state;
        if (state != VoiceTurnState.speaking) _currentSpokenText = '';
        if (state == VoiceTurnState.speaking) {
          // The assistant started speaking while a listening take was
          // open (e.g. its tool call finished after the first sentence):
          // drop that take instead of recording our own TTS and
          // transcribing it back as a fake user turn. Also drop any
          // pending wait so the OTHER listening agent(s) can take the
          // microphone and hear this speech.
          _micLease.cancelWaiter(this);
          _cancelTakeForAssistantSpeech();
          _micLease.release(this);
        }
        if (state == VoiceTurnState.listening) {
          if (_recording && _bargeInMonitor) {
            if (_transcript.trim().isNotEmpty) {
              // The agent finished while the user was (or just stopped)
              // speaking: finish/commit the take instead of throwing the
              // user's words away.
              unawaited(_finishRecording());
              notifyListeners();
              _notifyPeersTurnSettled();
              return;
            }
            _cancelMonitorTake();
          }
          if (_recording && _continuationMonitor) {
            if (_transcript.trim().isNotEmpty) {
              unawaited(_finishRecording());
              notifyListeners();
              _notifyPeersTurnSettled();
              return;
            }
            _cancelMonitorTake();
          }
          if (_active &&
              !_recording &&
              !_muted &&
              !_micSuspended &&
              !needsModelSetup &&
              _error == null) {
            _scheduleAutoListen();
          } else {
            _autoListenTimer?.cancel();
            _autoListenTimer = null;
          }
        } else {
          _autoListenTimer?.cancel();
          _autoListenTimer = null;
        }
        if (state == VoiceTurnState.speaking ||
            state == VoiceTurnState.thinking) {
          _scheduleMonitorForState();
        }
        notifyListeners();
        if (state == VoiceTurnState.listening || state == VoiceTurnState.idle) {
          _notifyPeersTurnSettled();
        }
      case VoiceLiveSpeechStartedEvent():
        _state = VoiceTurnState.listening;
        notifyListeners();
        _notifyPeersTurnSettled();
      case VoiceLiveTranscriptEvent(:final text):
        _transcript = text;
        _assistant = '';
        _assistantLineOpen = false;
        _assistantTurnCompleted = false;
        _error = null;
        _toolActivities = const [];
        _pendingAudioBytes = null;
        _pendingAudioFilename = null;
        notifyListeners();
      case VoiceLiveAssistantTurnCompleteEvent():
        // The LLM turn can complete BEFORE the live TTS first audio arrives
        // (short replies). Keep the current assistant transcript line OPEN
        // so the late VoiceLiveSpokenEvent updates it instead of appending
        // a duplicate; the next delta starts a fresh line.
        _assistant = '';
        _assistantTurnCompleted = true;
        notifyListeners();
      case VoiceLiveAssistantDeltaEvent(:final delta):
        _pendingAudioBytes = null;
        _pendingAudioFilename = null;
        if (_assistantTurnCompleted) {
          _assistantLineOpen = false;
          _assistantTurnCompleted = false;
        }
        _assistant += delta;
        if (_liveTextTts) {
          final full = _assistant.trim();
          if (full.isNotEmpty) {
            final last = _transcriptLines.isEmpty
                ? null
                : _transcriptLines.last;
            if (_assistantLineOpen &&
                last != null &&
                last.role == 'assistant') {
              if (last.text != full) {
                _transcriptLines[_transcriptLines.length -
                    1] = VoiceTranscriptEntry(
                  role: 'assistant',
                  text: full,
                  at: last.at,
                );
              }
            } else {
              _transcriptLines.add(
                VoiceTranscriptEntry(
                  role: 'assistant',
                  text: full,
                  at: DateTime.now(),
                ),
              );
              _assistantLineOpen = true;
            }
          }
        }
        if (!_firstDeltaLatencyLogged &&
            delta.trim().isNotEmpty &&
            _turnSubmittedAt != null) {
          _firstDeltaLatencyLogged = true;
          _logTurnLatency(
            'first_delta',
            DateTime.now().difference(_turnSubmittedAt!).inMilliseconds,
            {'chars': delta.length},
          );
        }
        notifyListeners();
      case VoiceLiveSpokenEvent(:final text):
        if (!_firstSpokenLatencyLogged &&
            text.trim().isNotEmpty &&
            _turnSubmittedAt != null) {
          _firstSpokenLatencyLogged = true;
          _logTurnLatency(
            'first_spoken',
            DateTime.now().difference(_turnSubmittedAt!).inMilliseconds,
            {'chars': text.length},
          );
        }
        if (_liveTextTts && _assistantLineOpen) {
          if (_transcriptLines.isNotEmpty &&
              _transcriptLines.last.role == 'assistant' &&
              text.trim().isNotEmpty &&
              _transcriptLines.last.text != text) {
            _transcriptLines[_transcriptLines.length -
                1] = VoiceTranscriptEntry(
              role: 'assistant',
              text: text,
              at: _transcriptLines.last.at,
            );
            notifyListeners();
          }
          _appendVoiceLog({
            'role': 'assistant',
            'text': text,
          }, addTranscript: false);
        } else {
          _appendVoiceLog({'role': 'assistant', 'text': text});
        }
        _currentSpokenText = text;
        _recentSelfSpoken.add((text: text, at: DateTime.now()));
        if (_recentSelfSpoken.length > 8) _recentSelfSpoken.removeAt(0);
        _broadcastSpokenText(text);
        notifyListeners();
      case VoiceLiveBargeInEvent():
        _playbackPaused = false;
        _currentSpokenText = '';
        _assistant = '';
        _assistantLineOpen = false;
        _assistantTurnCompleted = false;
        notifyListeners();
      case VoiceLiveEndCallEvent():
        debugPrint('[voice] assistant requested end call');
        unawaited(stop());
      case VoiceLiveErrorEvent(:final message):
        debugPrint('[voice] error $message');
        _archiveVoiceEvent('error', {'message': message});
        if (_pendingAudioBytes != null && !_audioFallbackAttempted) {
          // The voice routing model rejected the raw audio (e.g. a text-only
          // endpoint such as meta/muse-ember-1.1): retry the SAME turn via
          // speech-to-text instead of dead-ending the call.
          _audioFallbackAttempted = true;
          final bytes = _pendingAudioBytes!;
          final filename = _pendingAudioFilename ?? 'utterance.m4a';
          _pendingAudioBytes = null;
          _pendingAudioFilename = null;
          _error = null;
          _state = VoiceTurnState.thinking;
          notifyListeners();
          unawaited(_retryTurnThroughStt(bytes, filename));
          return;
        }
        _error = message;
        notifyListeners();
    }
  }

  /// Stops the session, cancelling any recording or playback.
  Future<void> stop() async {
    if (!_active && _session == null) return;
    final wasRecording = _recording;
    _recording = false;
    _active = false;
    _room.remove(this);
    for (final peer in List<VoiceLiveService>.of(_room)) {
      peer._flushPeerSpeechFor(roomLabel);
    }
    _currentSpokenText = '';
    _recentPeerSpeech.clear();
    _recentPeerNames.clear();
    _state = VoiceTurnState.idle;
    _needsAsrModel = false;
    _needsTtsModel = false;
    _autoListenTimer?.cancel();
    _autoListenTimer = null;
    _callTimer?.cancel();
    _callTimer = null;
    final callStartedAt = _callStartedAt;
    _callStartedAt = null;
    _archiveVoiceEvent('session_stop', {
      'durationMs': callStartedAt == null
          ? null
          : DateTime.now().difference(callStartedAt).inMilliseconds,
      'wasRecording': wasRecording,
      'wasSpeaking': _state == VoiceTurnState.speaking,
    });
    _pendingAudioBytes = null;
    _pendingAudioFilename = null;
    _micRequest++;
    _playbackPaused = false;
    _pausedWhileSpeaking = false;
    _setBargeInDucked(false);
    _pendingBargeText = '';
    _vadCandidate = false;
    _bargeInMonitor = false;
    _continuationMonitor = false;
    _continuationInterrupted = false;
    _interruptionDetected = false;
    _interruptedSpeech = null;
    _interruptedAtMs = null;
    _vadBytes.clear();
    _vadQueue.clear();
    _vadDetector.reset();
    _peerVadActive = false;
    _monitorTimer?.cancel();
    _monitorTimer = null;
    _recentSelfSpoken.clear();
    _flutterSink = null;
    _stopLevelPolling();
    _micLease.cancelWaiter(this);
    _detachToolEvents();
    _toolActivities = const [];
    _micLease.release(this);
    final session = _session;
    _session = null;
    final events = _events;
    _events = null;
    final bridge = _ownedBridge;
    _ownedBridge = null;
    final subagent = _ownedVoiceSubagent;
    _ownedVoiceSubagent = null;
    // The overlay leaves immediately; the audio cleanup below is awaited by
    // callers that care (tests/host shutdown) but never blocks the close UX.
    notifyListeners();
    await _cancelLiveStt();
    if (wasRecording) {
      try {
        await _asr.stopRecording();
      } on Object {
        // Best effort — the session is being torn down.
      } finally {
        _micLease.release(this);
      }
    }
    await events?.cancel();
    await session?.dispose();
    await _flushVoiceArchive(callStartedAt);
    if (bridge != null) await bridge.dispose();
    subagent?.dispose();
    if (service != null && subagent != null && callStartedAt != null) {
      final elapsed = _callElapsedAt(callStartedAt);
      await subagent.flushSession();
      if (elapsed >= const Duration(seconds: 1)) {
        final turns = _voiceCallTranscript(subagent);
        if (turns.isNotEmpty) {
          String? title;
          for (final turn in turns) {
            if (turn.role == 'user' && turn.text.trim().isNotEmpty) {
              title = _oneLine(turn.text, 80);
              break;
            }
          }
          try {
            // Record the history card first so it shows immediately with
            // the child sessionId; the id is already known before the
            // end-of-call digest runs.
            await service!.recordVoiceCall(
              title: title ?? 'Voice call',
              duration: elapsed,
              transcript: turns,
              sessionId: subagent.voiceSessionId,
            );
          } on Object catch (error) {
            debugPrint('[voice] call history record failed: $error');
          }
        }
      }
      // ALWAYS compact the voice child session at the end of the call so
      // the final conversation digest persists after closing.
      try {
        await subagent.compactOnClose();
      } on Object catch (error) {
        debugPrint('[voice] end-of-call compaction failed: $error');
      }
    }
  }

  static String? _effectiveVoiceLanguage(
    VoiceSessionSettings? sessionVoice,
    MediaSlotOverride? globalSlot,
  ) {
    final sessionLanguage = sessionVoice?.voiceLanguage;
    if (sessionLanguage != null && sessionLanguage.isNotEmpty) {
      return sessionLanguage.toLowerCase() == 'auto' ? null : sessionLanguage;
    }
    final globalLanguage = globalSlot?.voiceLanguage;
    if (globalLanguage == null || globalLanguage.isEmpty) return null;
    return globalLanguage;
  }

  static Duration _callElapsedAt(DateTime startedAt) =>
      DateTime.now().difference(startedAt);

  static List<({String role, String text})> _voiceCallTranscript(
    VoiceChatSubagent subagent,
  ) {
    final turns = <({String role, String text})>[];
    for (final message in subagent.agent.state.messages) {
      if (message is UserMessage) {
        final text = _messageText(message.content);
        if (text.isEmpty || text.startsWith('[agent message')) continue;
        final cleaned = text
            .replaceAll(RegExp(r'^\[voice message\]\s*'), '')
            .replaceAll(RegExp(r'^\[voice from user\]\s*'), '')
            .replaceAll(voiceLiveControlInstruction, '')
            .replaceAll(voiceEndCallTag, '')
            .replaceAll(voiceIgnoreTag, '')
            .trim();
        if (cleaned.isNotEmpty) turns.add((role: 'user', text: cleaned));
      } else if (message is AssistantMessage) {
        final text = message.content
            .whereType<TextContent>()
            .map((block) => block.text)
            .join(' ')
            .replaceAll(voiceEndCallTag, '')
            .replaceAll(voiceIgnoreTag, '')
            .trim();
        if (text.isNotEmpty) turns.add((role: 'assistant', text: text));
      }
    }
    return turns;
  }

  static String _messageText(Object content) {
    if (content is String) return content.trim();
    if (content is List<ContentBlock>) {
      return content
          .whereType<TextContent>()
          .map((block) => block.text)
          .join(' ')
          .trim();
    }
    return '';
  }

  static String _oneLine(String text, int maxChars) {
    final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return flat.length <= maxChars
        ? flat
        : '${flat.substring(0, maxChars - 1)}…';
  }

  static String _audioMimeTypeForFilename(String filename) {
    final lower = filename.toLowerCase();
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.webm')) return 'audio/webm';
    if (lower.endsWith('.ogg')) return 'audio/ogg';
    if (lower.endsWith('.aac')) return 'audio/aac';
    if (lower.endsWith('.flac')) return 'audio/flac';
    return 'audio/mp4';
  }

  @override
  void dispose() {
    unawaited(stop());
    super.dispose();
  }
}

/// Turn-based [VoiceSttClient] over the app's existing ASR resolver.
final class _GatewayVoiceStt implements VoiceSttClient {
  _GatewayVoiceStt(this.service);

  final AgentService service;

  /// Starts the live realtime STT WebSocket when the transcription slot is
  /// configured for the AIIN streaming protocol; null keeps the turn-based
  /// post-stop path.
  Future<AiinRealtimeStSession?> startStreaming({
    void Function(String partial)? onPartial,
  }) async {
    final transcriber = await service.resolveAsrTranscriber();
    if (transcriber is! WhisperTranscriber) return null;
    final config = transcriber.config;
    if (!useAiinTranscriptionStreamConfig(
      baseUrl: config.baseUrl,
      modelId: config.modelId,
      streaming: transcriber.streaming,
    )) {
      return null;
    }
    final base = (config.baseUrl ?? '').trim();
    final language = service.mediaModelsStore
        ?.overrideFor(MediaSlot.transcription)
        ?.voiceLanguage;
    debugPrint(
      '[voice] ASR AIIN live start model=${config.modelId} '
      'baseUrl=${base.isEmpty ? 'https://api.aiin.by/v1' : base} '
      'language=${language ?? 'auto'}',
    );
    return AiinRealtimeStSession.connect(
      baseUrl: base.isEmpty ? 'https://api.aiin.by/v1' : base,
      apiKey: config.apiKey,
      language: language,
      modelId: config.modelId,
      connector: transcriber.ainWsConnector,
      timeout: const Duration(seconds: 4),
      onPartial: onPartial,
    );
  }

  Future<String?> _transcribeLiveReplay(
    WhisperTranscriber transcriber,
    Uint8List wav, {
    String? language,
  }) async {
    final config = transcriber.config;
    if (!useAiinTranscriptionStreamConfig(
      baseUrl: config.baseUrl,
      modelId: config.modelId,
      streaming: transcriber.streaming,
    )) {
      return null;
    }
    final pcm = wavPcm16To16kMono(wav);
    if (pcm == null || pcm.isEmpty) return null;
    final base = (config.baseUrl ?? '').trim();
    final languageHint =
        service.mediaModelsStore
            ?.overrideFor(MediaSlot.transcription)
            ?.voiceLanguage ??
        language;
    for (var attempt = 0; attempt < 3; attempt++) {
      // Never open a replay stream on top of an active recording/monitor
      // stream: the AIN model allows one stream and would reject us with
      // `model busy` (and the retry storm delays the real transcript).
      if (AiinRealtimeStSession.activeStreams > 0) return null;
      AiinRealtimeStSession? live;
      try {
        live = await AiinRealtimeStSession.connect(
          baseUrl: base.isEmpty ? 'https://api.aiin.by/v1' : base,
          apiKey: config.apiKey,
          language: languageHint,
          modelId: config.modelId,
          connector: transcriber.ainWsConnector,
          timeout: const Duration(seconds: 4),
        );
        live.addPcm(pcm);
        final text = await live.finish();
        if (text.trim().isNotEmpty) return text;
        return null;
      } on Object catch (error) {
        final busy = error.toString().toLowerCase().contains('model busy');
        debugPrint(
          '[voice] live ST replay attempt ${attempt + 1} failed ($error)',
        );
        if (live != null) {
          try {
            await live.cancel();
          } on Object {
            // Best effort.
          }
        }
        if (!busy || attempt == 2) return null;
        await Future<void>.delayed(Duration(milliseconds: 250 * (attempt + 1)));
      }
    }
    return null;
  }

  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) async {
    final watch = Stopwatch()..start();
    final transcriber = await service.resolveAsrTranscriber();
    if (transcriber == null) throw StateError(asrNoEndpointMessage);
    if (transcriber is WhisperTranscriber) {
      debugPrint(
        '[voice] stt model=${transcriber.config.modelId} '
        'baseUrl=${transcriber.config.baseUrl}',
      );
    }
    debugPrint('[voice] stt request bytes=${wav.length}');
    // The live stream can fail transiently when two agents race the same
    // AIIN realtime model ("model busy: a stream is already active"). Replay
    // the recorded PCM through a fresh live session with short backoff
    // before falling back to the slower batch transcription.
    if (transcriber is WhisperTranscriber) {
      final live = await _transcribeLiveReplay(
        transcriber,
        wav,
        language: language,
      );
      if (live != null) {
        debugPrint(
          '[voice] stt live replay ms=${watch.elapsedMilliseconds} '
          'chars=${live.length}',
        );
        return live;
      }
    }
    final text = transcriber is WhisperTranscriber
        ? await transcriber.transcribe(
            bytes: wav,
            filename: filename ?? 'utterance.wav',
            language: language,
            preferBatch: true,
          )
        : await transcriber.transcribe(
            bytes: wav,
            filename: filename ?? 'utterance.wav',
            language: language,
          );
    debugPrint(
      '[voice] stt response ms=${watch.elapsedMilliseconds} '
      'chars=${text.length}',
    );
    return text;
  }
}

/// TTS client over the existing `audioTts` media gateway.
final class _GatewayVoiceTts
    implements
        VoiceTtsClient,
        VoiceStreamingTtsClient,
        VoiceLiveTextTtsClient,
        VoiceTtsLifecycle {
  _GatewayVoiceTts(
    this.service, {
    this.wholeTextStreaming = false,
    this.liveTtsEndpoint,
    this.onEvent,
  });

  final AgentService service;
  final void Function(String, [Map<String, Object?>])? onEvent;

  /// True when the `audioTts` slot uses the AIIN streaming WebSocket: one
  /// request must carry the whole assistant turn text (no sentence splits).
  final bool wholeTextStreaming;

  /// Resolved AIIN endpoint for the live-text turn path (null for other
  /// streaming TTS endpoints).
  final MediaEndpoint? liveTtsEndpoint;

  @override
  bool get streamsWholeText => wholeTextStreaming;

  @override
  bool get streamsLiveText => liveTtsEndpoint != null;

  @override
  VoiceTtsTurnStream startLiveTurn({String? voice}) {
    final endpoint = liveTtsEndpoint;
    final gateway = service.mediaGateway;
    if (endpoint == null || gateway == null) {
      throw StateError('Live text TTS is not configured for this session.');
    }
    final sessionVoice = service.mediaModelsStore
        ?.voiceSessionSettings(service.sessionId)
        ?.voice;
    final effectiveVoice = (sessionVoice != null && sessionVoice.isNotEmpty)
        ? sessionVoice
        : voice;
    final inner = gateway
        .ainTtsSessionFor(endpoint)
        .startLive(voice: effectiveVoice);
    debugPrint(
      '[voice] tts live request voice=${effectiveVoice ?? '-'} '
      'model=${endpoint.modelId}',
    );
    return _GatewayLiveTurn(inner, onEvent);
  }

  @override
  Future<void> close() async {
    await service.mediaGateway?.closeAiinTtsSession();
  }

  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) async* {
    final gateway = service.mediaGateway;
    if (gateway == null) {
      throw StateError('No TTS model is configured for voice mode.');
    }
    final watch = Stopwatch()..start();
    final sessionVoice = service.mediaModelsStore
        ?.voiceSessionSettings(service.sessionId)
        ?.voice;
    final effectiveVoice = (sessionVoice != null && sessionVoice.isNotEmpty)
        ? sessionVoice
        : voice;
    debugPrint('[voice] tts request chars=${text.length}');
    var first = true;
    var chunks = 0;
    var bytes = 0;
    await for (final chunk in gateway.speakStream(
      text: text,
      voice: effectiveVoice,
      liveChunks: true,
    )) {
      if (first) {
        first = false;
        debugPrint(
          '[voice] tts first audio ms=${watch.elapsedMilliseconds} '
          'bytes=${chunk.length}',
        );
        onEvent?.call('tts_first_audio', {
          'ms': watch.elapsedMilliseconds,
          'bytes': chunk.length,
          'chars': text.length,
        });
      }
      chunks++;
      bytes += chunk.length;
      yield chunk;
    }
    debugPrint(
      '[voice] tts stream done ms=${watch.elapsedMilliseconds} '
      'chunks=$chunks bytes=$bytes',
    );
    onEvent?.call('tts_stream_done', {
      'ms': watch.elapsedMilliseconds,
      'chunks': chunks,
      'bytes': bytes,
      'chars': text.length,
    });
  }
}

/// Streaming PCM sink: pushes frames into this agent's native graph
/// (`fah/stream_audio`: one AVAudioEngine/AudioTrack per streamId) and falls
/// back to the chunked [FaChatHost] playback on hosts without the channel
/// (web/older builds).
/// Wraps one AIIN live-text turn with the same diagnostics as the
/// sentence-stream path (`tts_first_audio` / `tts_stream_done`).
final class _GatewayLiveTurn implements VoiceTtsTurnStream {
  _GatewayLiveTurn(this._inner, this._onEvent);

  final VoiceTtsTurnStream _inner;
  final void Function(String, [Map<String, Object?>])? _onEvent;
  final Stopwatch _watch = Stopwatch()..start();
  Stream<Uint8List>? _audio;
  var _chunks = 0;
  var _bytes = 0;

  @override
  void addText(String text) => _inner.addText(text);

  @override
  void finish() {
    debugPrint('[voice] tts live text done ms=${_watch.elapsedMilliseconds}');
    _inner.finish();
  }

  @override
  Future<void> cancel() => _inner.cancel();

  @override
  Stream<Uint8List> get audio => _audio ??= _wrap();

  Stream<Uint8List> _wrap() async* {
    var first = true;
    await for (final chunk in _inner.audio) {
      if (first) {
        first = false;
        debugPrint(
          '[voice] tts first audio ms=${_watch.elapsedMilliseconds} '
          'bytes=${chunk.length}',
        );
        _onEvent?.call('tts_first_audio', {
          'ms': _watch.elapsedMilliseconds,
          'bytes': chunk.length,
        });
      }
      _chunks++;
      _bytes += chunk.length;
      // Wrap each raw PCM frame in a playable WAV envelope: the native
      // sink strips the header and the legacy chunked player needs it.
      yield aiinPcm24kToWav(chunk);
    }
    debugPrint(
      '[voice] tts stream done ms=${_watch.elapsedMilliseconds} '
      'chunks=$_chunks bytes=$_bytes',
    );
    _onEvent?.call('tts_stream_done', {
      'ms': _watch.elapsedMilliseconds,
      'chunks': _chunks,
      'bytes': _bytes,
    });
  }
}

final class _FlutterVoiceAudioSink implements VoiceStreamingAudioSink {
  _FlutterVoiceAudioSink({this.speed, this.onPcm, this.onEvent})
    : _player = PcmStreamPlayer(streamId: 'voice-${_nextStreamId++}');

  /// Live TTS speaking-rate getter (audioTts slot's `voiceSpeed`, 1.0 default).
  final double Function()? speed;

  /// Receives the unwrapped PCM16 24 kHz mono payload of every TTS chunk
  /// (used to archive the assistant side of the call for later analysis).
  final void Function(Uint8List pcm)? onPcm;

  /// Diagnostics callback backed by the call archive's `events.jsonl`.
  final void Function(String, [Map<String, Object?>])? onEvent;
  bool _firstPushLogged = false;

  static int _nextStreamId = 0;
  final PcmStreamPlayer _player;
  var _nativeUnavailable = false;
  double? _appliedSpeed;
  double _volume = 1.0;
  Future<void> _legacyChain = Future<void>.value();
  var _paused = false;
  Completer<void>? _resumeCompleter;
  Future<void>? _resumeInFlight;
  final List<Uint8List> _pausedPcm = [];
  int _clearGeneration = 0;
  int _utterancePcmBytes = 0;

  double get _rate => (speed?.call() ?? 1.0).clamp(0.5, 2.0).toDouble();

  Future<bool> _ensureNative(double rate) async {
    if (_nativeUnavailable) return false;
    try {
      if (!_player.isStarted) {
        await _player.start(sampleRate: 24000, channels: 1, speed: rate);
        _appliedSpeed = rate;
        if (_volume != 1.0) await _player.setVolume(_volume);
        debugPrint(
          '[voice] stream audio start speed=${rate.toStringAsFixed(1)} '
          'volume=${_volume.toStringAsFixed(2)}',
        );
        onEvent?.call('stream_audio_start', {'speed': rate, 'volume': _volume});
      } else if (_appliedSpeed != rate) {
        await _player.setSpeed(rate);
        _appliedSpeed = rate;
      }
      return true;
    } on StreamAudioUnavailableException catch (error) {
      _nativeUnavailable = true;
      debugPrint('[voice] stream audio unavailable ($error); using chunks');
      return false;
    } on Object catch (error) {
      _nativeUnavailable = true;
      onEvent?.call('stream_audio_failed', {'error': '$error'});
      debugPrint('[voice] stream audio start failed ($error); using chunks');
      return false;
    }
  }

  Future<void> _pushNative(Uint8List pcm16) async {
    final rate = _rate;
    if (await _ensureNative(rate)) {
      try {
        // The gateway wraps live chunks in a 44-byte WAV header for the
        // chunked fallback; the native PCM graph must get payload only
        // (headers played as samples are a click at every boundary).
        final pcm = pcmPayloadFromChunk(pcm16);
        await _player.push(pcm);
        if (!_firstPushLogged) {
          _firstPushLogged = true;
          onEvent?.call('stream_audio_first_push', {
            'bytes': pcm.length,
            'speed': rate,
          });
        }
        debugPrint(
          '[voice] stream push bytes=${pcm.length} '
          'speed=${rate.toStringAsFixed(1)}',
        );
        return;
      } on StreamAudioUnavailableException catch (error) {
        _nativeUnavailable = true;
        debugPrint('[voice] stream push unavailable ($error); using chunks');
      }
    }
    _legacyChain = _legacyChain.then((_) async {
      final watch = Stopwatch()..start();
      debugPrint(
        '[voice] audio play bytes=${pcm16.length} '
        'speed=${rate.toStringAsFixed(1)}',
      );
      await FaChatHost.playSpeechAndWait(pcm16, owner: this, speed: rate);
      debugPrint(
        '[voice] audio done ms=${watch.elapsedMilliseconds} '
        'bytes=${pcm16.length}',
      );
    });
  }

  @override
  Future<void> enqueue(Uint8List pcm16) async {
    final pcm = pcmPayloadFromChunk(pcm16);
    _utterancePcmBytes += pcm.length;
    onPcm?.call(pcm);
    // While paused (or flushing the pause buffer) keep chunks in Dart instead
    // of writing them into a paused native track: a full Android AudioTrack
    // buffer would block its executor and make stop/resume deadlock.
    if (_paused || _resumeInFlight != null) {
      _pausedPcm.add(pcm16);
      return;
    }
    await _pushNative(pcm16);
  }

  /// Lowers the live output gain while the barge-in monitor listens, so the
  /// microphone/STT can hear the user over this agent's own TTS echo.
  Future<void> setDucked(bool ducked) async {
    final next = ducked ? 0.35 : 1.0;
    if (_volume == next) return;
    _volume = next;
    if (!_nativeUnavailable && _player.isStarted) {
      try {
        await _player.setVolume(_volume);
      } on Object {
        // Best effort — the legacy chunk path has no gain control.
      }
    }
    debugPrint('[voice] stream volume=${_volume.toStringAsFixed(2)}');
  }

  /// Pauses this agent's audio output; new chunks stay buffered in Dart.
  Future<void> pause() async {
    if (_paused) return;
    _paused = true;
    _resumeCompleter = Completer<void>();
    if (!_nativeUnavailable && _player.isStarted) {
      try {
        await _player.pause();
      } on Object {
        // Best effort — buffering in Dart still pauses future chunks.
      }
    }
    debugPrint('[voice] stream pause');
  }

  /// Resumes playback and flushes chunks buffered while paused.
  Future<void> resume() async {
    if (!_paused) return;
    _paused = false;
    final op = _resumeAndFlush();
    _resumeInFlight = op;
    try {
      await op;
    } finally {
      if (identical(_resumeInFlight, op)) _resumeInFlight = null;
    }
  }

  Future<void> _resumeAndFlush() async {
    final generation = _clearGeneration;
    final pausedCompleter = _resumeCompleter;
    if (!_nativeUnavailable && _player.isStarted) {
      try {
        await _player.resume();
      } on Object {
        // Best effort.
      }
    }
    while (_pausedPcm.isNotEmpty &&
        generation == _clearGeneration &&
        !_paused) {
      final chunk = _pausedPcm.removeAt(0);
      await _pushNative(chunk);
    }
    if (generation == _clearGeneration) {
      if (identical(_resumeCompleter, pausedCompleter)) {
        _resumeCompleter = null;
      }
      pausedCompleter?.complete();
    }
    debugPrint('[voice] stream resume');
  }

  @override
  Future<void> play(Uint8List pcm16) async {
    await enqueue(pcm16);
    await drain();
  }

  @override
  Future<void> drain() async {
    while (true) {
      if (_paused) {
        final completer = _resumeCompleter;
        if (completer != null) {
          await completer.future;
          continue;
        }
      }
      final resumeOp = _resumeInFlight;
      if (resumeOp != null) {
        await resumeOp;
        continue;
      }
      break;
    }
    if (!_nativeUnavailable && _player.isStarted) {
      final watch = Stopwatch()..start();
      // Expected wall time for the PCM already pushed; a native drain that
      // never completes (AVAudioPlayerNode/engine stall -> UI stuck on
      // "Speaking" with silence) must not freeze the turn forever.
      final expectedMs = (_utterancePcmBytes / (24000 * 2) / _rate * 1000)
          .ceil();
      final guardMs = (expectedMs * 1.6 + 1500).clamp(4000, 180000).toInt();
      try {
        await _player.drain().timeout(Duration(milliseconds: guardMs));
        debugPrint('[voice] stream drain ms=${watch.elapsedMilliseconds}');
      } on TimeoutException {
        debugPrint(
          '[voice] stream drain stalled after ${watch.elapsedMilliseconds}ms '
          '(expected ~${expectedMs}ms, bytes=$_utterancePcmBytes); resetting '
          'native player',
        );
        onEvent?.call('stream_drain_stalled', {
          'elapsedMs': watch.elapsedMilliseconds,
          'expectedMs': expectedMs,
          'bytes': _utterancePcmBytes,
        });
        try {
          await _player.stop();
        } on Object {
          // Best effort.
        }
      }
      _utterancePcmBytes = 0;
      return;
    }
    _utterancePcmBytes = 0;
    await _legacyChain;
  }

  @override
  Future<void> clear() async {
    _clearGeneration++;
    _utterancePcmBytes = 0;
    _paused = false;
    _pausedPcm.clear();
    _resumeInFlight = null;
    final completer = _resumeCompleter;
    _resumeCompleter = null;
    completer?.complete();
    _appliedSpeed = null;
    if (!_nativeUnavailable && _player.isStarted) {
      try {
        await _player.stop();
      } on Object {
        // Best effort.
      }
    }
    await FaChatHost.stopSpeech();
    _legacyChain = Future<void>.value();
  }
}
