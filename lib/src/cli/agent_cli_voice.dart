/// Live voice2voice CLI mode (`/voice`).
///
/// The CLI panel uses the shared SDK [VoiceAgentMode] over the ONE active
/// agent: audio enters through the host edge, transcripts steer the active
/// agent, assistant deltas are spoken through the configured TTS adapter,
/// and the voice-agent prompt plus `VOICE.md` is injected into that agent
/// (restored when voice mode stops).
library;

import 'dart:async';

import 'package:http/http.dart' as http;

import '../voice/voice_live.dart';
import 'agent_cli.dart';

final Expando<_CliVoiceState> _cliVoiceStates = Expando<_CliVoiceState>();

final class _CliVoiceState {
  VoiceAgentMode? mode;
  StreamSubscription<VoiceLiveEvent>? events;
  VoiceCliAudioEdge? edge;
}

/// `/voice` live session members of [AgentCli].
extension AgentCliVoice on AgentCli {
  /// Whether a live voice session is currently active.
  bool get voiceLiveActive => _cliVoiceStates[this]?.mode?.active ?? false;

  /// `/voice [on|off|stop|toggle]`: toggle voice mode on the active agent
  /// (bare `/voice` switches it on when off and off when on).
  Future<void> voiceSlash(String rest) async {
    final state = _cliVoiceStates[this] ??= _CliVoiceState();
    final arg = rest.trim().toLowerCase();
    final active = state.mode?.active ?? false;
    if (arg.isEmpty || arg == 'toggle') {
      if (active) {
        await _stopVoice(state);
      } else {
        await _startVoice(state);
      }
      return;
    }
    if (arg == 'on' || arg == 'start') {
      if (active) {
        io.writeln('[voice] already active; use /voice off');
        return;
      }
      await _startVoice(state);
      return;
    }
    if (arg == 'off' || arg == 'stop') {
      if (!active) {
        io.writeln('[voice] no active voice session');
        return;
      }
      await _stopVoice(state);
      return;
    }
    io.writeln('[voice] usage: /voice [on|off]');
  }

  Future<void> _startVoice(_CliVoiceState state) async {
    final edge = await _openEdge();
    if (edge == null) return;
    final key = await _voiceKey();
    if (key.trim().isEmpty) {
      await _discardEdge(edge);
      io.writeln('[voice] no API key: set OPENROUTER_API_KEY');
      return;
    }
    final mode = _buildMode(edge, key);
    state
      ..mode = mode
      ..edge = edge
      ..events = null;
    try {
      await mode.start();
      state.events = mode.events.listen(_onVoiceEvent);
      io.writeln('[voice] live — speak; /voice to stop');
      io.writeln('[voice] listening');
    } on Object catch (error) {
      io.writeln('[voice] could not start: $error');
      await _stopVoice(state);
    }
  }

  Future<VoiceCliAudioEdge?> _openEdge() async {
    final factory = config.voiceAudioFactory;
    if (factory == null) {
      _printNoBackend();
      return null;
    }
    try {
      final edge = await factory();
      if (edge == null) _printNoBackend();
      return edge;
    } on Object catch (error) {
      io.writeln('[voice] audio backend failed: $error');
      return null;
    }
  }

  Future<void> _discardEdge(VoiceCliAudioEdge edge) async {
    await edge.source.stop();
    await edge.sink.clear();
  }

  Future<String> _voiceKey() async =>
      await resolveMediaKey('OPENROUTER_API_KEY') ??
      config.envVarValue?.call('OPENROUTER_API_KEY') ??
      apiKey;

  VoiceAgentMode _buildMode(VoiceCliAudioEdge edge, String key) {
    final env = config.envVarValue;
    final audio = _audioConfig(envOrNull: env, apiKey: key);
    final client = config.modelsHttpClient ?? http.Client();
    return VoiceAgentMode(
      agent: agent,
      source: edge.source,
      sink: edge.sink,
      stt: OpenRouterVoiceSttAdapter(
        audio,
        client: client,
        model: env?.call('FA_VOICE_STT_MODEL'),
      ),
      tts: OpenRouterVoiceTtsAdapter(
        audio,
        client: client,
        model: env?.call('FA_VOICE_TTS_MODEL'),
      ),
      steer: (text) => steerResolved(text),
      voiceInstructionsLoader: voiceMdLoader(
        config.env,
        homeDir: config.homeDir,
      ),
      language: env?.call('FA_VOICE_LANGUAGE'),
      voice: env?.call('FA_VOICE_TTS_VOICE'),
      logger: (message) {
        if (message.startsWith('[voice]')) io.writeln(message);
      },
    );
  }

  OpenRouterAudioConfig _audioConfig({
    required String? Function(String name)? envOrNull,
    required String apiKey,
  }) => OpenRouterAudioConfig(
    apiKey: apiKey,
    baseUrl:
        envOrNull?.call('FA_VOICE_BASE_URL') ?? 'https://openrouter.ai/api/v1',
    sttModel:
        envOrNull?.call('FA_VOICE_STT_MODEL') ?? 'google/gemini-2.5-flash-lite',
    ttsModel: envOrNull?.call('FA_VOICE_TTS_MODEL') ?? 'openai/gpt-audio-mini',
    voice: envOrNull?.call('FA_VOICE_TTS_VOICE') ?? 'alloy',
  );

  void _printNoBackend() {
    io.writeln(
      '[voice] audio backend unavailable: this host has no microphone '
      'edge (macOS needs ffmpeg + ffplay)',
    );
  }

  void _onVoiceEvent(VoiceLiveEvent event) {
    final line = voiceCliEventLine(event);
    if (line != null) io.writeln(line);
  }

  Future<void> _stopVoice(_CliVoiceState state) async {
    final mode = state.mode;
    final events = state.events;
    final edge = state.edge;
    state
      ..mode = null
      ..events = null
      ..edge = null;
    await events?.cancel();
    if (mode != null) {
      await mode.dispose();
      io.writeln('[voice] stopped');
    }
    if (mode == null && edge != null) {
      await edge.source.stop();
      await edge.sink.clear();
    }
  }
}

/// Fixed CLI lines for live-voice events whose text carries no payload
/// (null = silent event).
const Map<Type, String?> _voiceCliStaticLines = {
  VoiceLiveSpeechStartedEvent: '[voice] speech detected',
  VoiceLiveAssistantDeltaEvent: null,
  VoiceLiveAssistantTurnCompleteEvent: null,
  VoiceLiveSpokenEvent: null,
  VoiceLiveBargeInEvent: '[voice] barge-in — playback cancelled',
  VoiceLiveReplySuspendedEvent: '[voice] reply suspended on barge-in',
  VoiceLiveReplyResumedEvent: '[voice] false interruption — resume',
  VoiceLiveEndCallEvent: '[voice] end-call marker',
};

/// Renders one live-voice event as a CLI status line (null = silent event).
String? voiceCliEventLine(VoiceLiveEvent event) => switch (event) {
  VoiceLiveStateEvent(:final state) => '[voice] ${state.name}',
  VoiceLiveTranscriptEvent(:final text) => '[voice] you: $text',
  VoiceLiveErrorEvent(:final message) => '[voice] error: $message',
  VoiceLivePlayedTruncateEvent(:final truncation) =>
    '[voice] played ${truncation.playedMs} ms '
        '(${truncation.heard.length}/${truncation.sent.length} chars heard)',
  VoiceTurnLatencyEvent(:final record) => '[voice] ${record.logLine}',
  _ => _voiceCliStaticLines[event.runtimeType],
};
