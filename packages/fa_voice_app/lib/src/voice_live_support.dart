// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';


import 'aiin_voice_stream.dart';
import 'asr_service.dart';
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
    this.at,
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

  /// When the tool call started. Used to place the card in the shared
  /// transcript timeline. Null for legacy rows created before timestamps.
  final DateTime? at;

  VoiceToolActivity copyWith({
    bool? running,
    bool? isError,
    String? result,
    String? summary,
    DateTime? at,
  }) => VoiceToolActivity(
    id: id,
    name: name,
    summary: summary ?? this.summary,
    running: running ?? this.running,
    isError: isError ?? this.isError,
    result: result ?? this.result,
    at: at ?? this.at,
  );
}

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

/// Turn-based [VoiceSttClient] over the app's existing ASR resolver.
final class GatewayVoiceStt implements VoiceSttClient {
  GatewayVoiceStt(this.service);

  final dynamic service;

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
final class GatewayVoiceTts
    implements
        VoiceTtsClient,
        VoiceStreamingTtsClient,
        VoiceLiveTextTtsClient,
        VoiceTtsLifecycle {
  GatewayVoiceTts(
    this.service, {
    this.wholeTextStreaming = false,
    this.liveTtsEndpoint,
    this.onEvent,
  });

  final dynamic service;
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
    return GatewayLiveTurn(inner, onEvent);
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
      bytes += chunk.length as int;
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
final class GatewayLiveTurn implements VoiceTtsTurnStream {
  GatewayLiveTurn(this._inner, this._onEvent);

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

final class FlutterVoiceAudioSink implements VoiceStreamingAudioSink {
  FlutterVoiceAudioSink({this.speed, this.onPcm, this.onEvent})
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
  int _utteranceFrames = 0;
  int _utteranceMaxGapMs = 0;
  DateTime? _lastFrameAt;
  int _utteranceUnderrunsStart = 0;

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
    final now = DateTime.now();
    if (_utteranceFrames == 0) {
      _utteranceUnderrunsStart = _player.underruns;
      _utteranceMaxGapMs = 0;
    } else if (_lastFrameAt != null) {
      final gapMs = now.difference(_lastFrameAt!).inMilliseconds;
      if (gapMs > _utteranceMaxGapMs) _utteranceMaxGapMs = gapMs;
    }
    _lastFrameAt = now;
    _utteranceFrames++;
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
        final underruns = (_player.underruns - _utteranceUnderrunsStart).clamp(
          0,
          1 << 30,
        );
        debugPrint(
          '[voice] stream drain ms=${watch.elapsedMilliseconds} '
          'frames=$_utteranceFrames bytes=$_utterancePcmBytes '
          'max_gap_ms=$_utteranceMaxGapMs underruns=$underruns',
        );
        onEvent?.call('stream_drain', {
          'ms': watch.elapsedMilliseconds,
          'frames': _utteranceFrames,
          'bytes': _utterancePcmBytes,
          'maxGapMs': _utteranceMaxGapMs,
          'underruns': underruns,
        });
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
      _resetUtteranceStats();
      return;
    }
    _resetUtteranceStats();
    await _legacyChain;
  }

  void _resetUtteranceStats() {
    _utterancePcmBytes = 0;
    _utteranceFrames = 0;
    _utteranceMaxGapMs = 0;
    _lastFrameAt = null;
  }

  @override
  Future<void> clear() async {
    _clearGeneration++;
    _resetUtteranceStats();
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
