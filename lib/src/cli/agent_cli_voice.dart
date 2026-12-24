/// Live voice2voice CLI mode (`/voice`).
///
/// The CLI panel uses the same pure `fa_voice` session as the app: audio
/// enters through the host edge, transcripts steer the ONE active agent via
/// [AgentCliSteering.steerResolved], and assistant deltas are spoken through
/// the configured TTS adapter.
library;

import 'dart:async';

import 'package:fa_llm/fa_llm.dart';
import 'package:http/http.dart' as http;

import '../voice/voice_live.dart';
import 'agent_cli.dart';

final Expando<_CliVoiceState> _cliVoiceStates = Expando<_CliVoiceState>();

final class _CliVoiceState {
  VoiceLiveSession? session;
  AgentVoiceChatBridge? bridge;
  StreamSubscription<VoiceLiveEvent>? events;
  VoiceCliAudioEdge? edge;
}

/// `/voice` live session members of [AgentCli].
extension AgentCliVoice on AgentCli {
  /// Whether a live voice session is currently active.
  bool get voiceLiveActive => _cliVoiceStates[this]?.session != null;

  /// `/voice [stop]`: start a live voice session on top of the active
  /// session, or stop the running one. Transcripts steer the active agent.
  Future<void> voiceSlash(String rest) async {
    final state = _cliVoiceStates[this] ??= _CliVoiceState();
    final arg = rest.trim().toLowerCase();
    if (state.session != null &&
        (arg.isEmpty || arg == 'stop' || arg == 'off')) {
      await _stopVoice(state);
      io.writeln('[voice] stopped');
      return;
    }
    if (state.session != null) {
      io.writeln('[voice] already active; use /voice stop');
      return;
    }
    if (arg == 'stop' || arg == 'off') {
      io.writeln('[voice] no active voice session');
      return;
    }
    await _startVoice(state);
  }

  Future<void> _startVoice(_CliVoiceState state) async {
    final factory = config.voiceAudioFactory;
    if (factory == null) {
      io.writeln(
        '[voice] audio backend unavailable: this host has no microphone '
        'edge (macOS needs ffmpeg + ffplay)',
      );
      return;
    }
    VoiceCliAudioEdge? edge;
    try {
      edge = await factory();
    } on Object catch (error) {
      io.writeln('[voice] audio backend failed: $error');
      return;
    }
    if (edge == null) {
      io.writeln(
        '[voice] audio backend unavailable: this host has no microphone '
        'edge (macOS needs ffmpeg + ffplay)',
      );
      return;
    }
    final key =
        await resolveMediaKey('OPENROUTER_API_KEY') ??
        config.envVarValue?.call('OPENROUTER_API_KEY') ??
        apiKey;
    if (key.trim().isEmpty) {
      await edge.source.stop();
      await edge.sink.clear();
      io.writeln('[voice] no API key: set OPENROUTER_API_KEY');
      return;
    }
    final env = config.envVarValue;
    final sttModel = env?.call('FA_VOICE_STT_MODEL');
    final ttsModel = env?.call('FA_VOICE_TTS_MODEL');
    final voice = env?.call('FA_VOICE_TTS_VOICE');
    final language = env?.call('FA_VOICE_LANGUAGE');
    final configAudio = OpenRouterAudioConfig(
      apiKey: key,
      baseUrl: env?.call('FA_VOICE_BASE_URL') ?? 'https://openrouter.ai/api/v1',
      sttModel: sttModel ?? 'google/gemini-2.5-flash-lite',
      ttsModel: ttsModel ?? 'openai/gpt-audio-mini',
      voice: voice ?? 'alloy',
    );
    final http.Client client = config.modelsHttpClient ?? http.Client();
    final bridge = AgentVoiceChatBridge(
      agent: agent,
      steer: (text) => steerResolved(text),
      attributionPrefix: '',
    );
    final session = VoiceLiveSession(
      source: edge.source,
      sink: edge.sink,
      stt: OpenRouterVoiceSttAdapter(
        configAudio,
        client: client,
        model: sttModel,
      ),
      tts: OpenRouterVoiceTtsAdapter(
        configAudio,
        client: client,
        model: ttsModel,
      ),
      chat: bridge,
      config: VoiceLiveConfig(language: language, voice: voice),
    );
    state
      ..session = session
      ..bridge = bridge
      ..edge = edge
      ..events = session.events.listen(_onVoiceEvent);
    try {
      await session.start();
      io.writeln('[voice] live — speak; /voice to stop');
      io.writeln('[voice] listening');
    } on Object catch (error) {
      io.writeln('[voice] could not start: $error');
      await _stopVoice(state);
    }
  }

  void _onVoiceEvent(VoiceLiveEvent event) {
    final line = voiceCliEventLine(event);
    if (line != null) io.writeln(line);
  }

  Future<void> _stopVoice(_CliVoiceState state) async {
    final session = state.session;
    final bridge = state.bridge;
    final events = state.events;
    final edge = state.edge;
    state
      ..session = null
      ..bridge = null
      ..events = null
      ..edge = null;
    await events?.cancel();
    await session?.dispose();
    await bridge?.dispose();
    if (session == null && edge != null) {
      await edge.source.stop();
      await edge.sink.clear();
    }
  }
}

/// Renders one live-voice event as a CLI status line (null = silent event).
String? voiceCliEventLine(VoiceLiveEvent event) => switch (event) {
  VoiceLiveStateEvent(:final state) => '[voice] ${state.name}',
  VoiceLiveSpeechStartedEvent() => '[voice] speech detected',
  VoiceLiveTranscriptEvent(:final text) => '[voice] you: $text',
  VoiceLiveAssistantDeltaEvent() => null,
  VoiceLiveAssistantTurnCompleteEvent() => null,
  VoiceLiveSpokenEvent() => null,
  VoiceLiveBargeInEvent() => '[voice] barge-in — playback cancelled',
  VoiceLiveEndCallEvent() => '[voice] end-call marker',
  VoiceLiveErrorEvent(:final message) => '[voice] error: $message',
};
