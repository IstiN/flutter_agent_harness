/// Host-agnostic live voice mode over ANY [Agent].
///
/// This is the SDK/CLI seam: a host provides an audio edge, STT/TTS clients
/// and its steering callback; the controller wires a `fa_voice`
/// [VoiceLiveSession], injects the voice-agent system prompt plus the
/// project's `VOICE.md` instructions into the active agent, and restores the
/// original prompt on stop. The same controller is reused by the CLI and can
/// wrap any agent/session.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';

import '../agent/agent.dart';
import '../env/execution_env.dart';
import '../prompts/project_context.dart' show loadVoiceMdInstructions;
import 'agent_voice_chat_bridge.dart';
import 'voice_agent_prompt.dart';

/// Live voice-mode controller bound to one [Agent].
final class VoiceAgentMode {
  /// Creates a voice mode over [agent].
  ///
  /// [voiceInstructionsLoader] supplies the current `VOICE.md` section; it
  /// is re-read before every voice turn so rules the voice agent writes to
  /// `VOICE.md` reach the next prompt immediately.
  VoiceAgentMode({
    required this.agent,
    required this.source,
    required this.sink,
    required this.stt,
    required this.tts,
    required FutureOr<void> Function(String text) steer,
    FutureOr<void> Function(String text)? continueText,
    FutureOr<void> Function(
      Uint8List bytes, {
      required String filename,
      required String mimeType,
    })?
    steerAudio,
    this.voiceInstructionsLoader,
    this.language,
    this.voice,
    this.attributionPrefix = '[voice from user] ',
    this.logger,
  }) {
    _steer = steer;
    _continueText = continueText;
    _steerAudio = steerAudio;
  }

  /// The active agent switched into voice mode.
  final Agent agent;

  /// Microphone edge.
  final VoiceAudioSource source;

  /// Speaker edge.
  final VoiceAudioSink sink;

  /// Speech-to-text adapter.
  final VoiceSttClient stt;

  /// Text-to-speech adapter.
  final VoiceTtsClient tts;

  /// Loads the current `VOICE.md` instructions (null = none).
  final Future<String> Function()? voiceInstructionsLoader;

  /// Optional STT language hint.
  final String? language;

  /// Optional TTS voice id.
  final String? voice;

  /// Attribution prefix for steered user transcripts.
  final String attributionPrefix;

  /// Optional diagnostics sink.
  final void Function(String message)? logger;

  late final FutureOr<void> Function(String text) _steer;
  late final FutureOr<void> Function(String text)? _continueText;
  late final FutureOr<void> Function(
    Uint8List bytes, {
    required String filename,
    required String mimeType,
  })?
  _steerAudio;

  VoiceLiveSession? _session;
  AgentVoiceChatBridge? _bridge;
  String? _baseSystemPrompt;
  var _disposed = false;

  /// Whether a live voice session is active.
  bool get active => _session != null;

  /// The underlying live session while active.
  VoiceLiveSession? get session => _session;

  /// Events from the current live session (empty when inactive).
  Stream<VoiceLiveEvent> get events =>
      _session?.events ?? const Stream<VoiceLiveEvent>.empty();

  /// Starts voice mode: injects the voice prompt + VOICE.md into [agent] and
  /// starts the live session.
  Future<void> start() async {
    if (_disposed || _session != null) return;
    final base = agent.state.systemPrompt;
    _baseSystemPrompt = base;
    try {
      await _refreshPrompt();
      final bridge = AgentVoiceChatBridge(
        agent: agent,
        steer: _steerWithRefresh,
        steerAudio: _steerAudio,
        continueText: _continueText,
        attributionPrefix: attributionPrefix,
      );
      final session = VoiceLiveSession(
        source: source,
        sink: sink,
        stt: stt,
        tts: tts,
        chat: bridge,
        config: VoiceLiveConfig(
          language: language,
          voice: voice,
          logger: logger,
        ),
      );
      _bridge = bridge;
      _session = session;
      await session.start();
    } on Object {
      await _disposeSession();
      _restorePrompt();
      rethrow;
    }
  }

  /// Stops voice mode and restores the agent's original system prompt.
  Future<void> stop() async {
    await _disposeSession();
    _restorePrompt();
  }

  /// Toggles voice mode on/off.
  Future<void> toggle() async {
    if (active) {
      await stop();
    } else {
      await start();
    }
  }

  /// Re-reads `VOICE.md` and refreshes the injected system prompt.
  Future<void> refreshVoiceInstructions() => _refreshPrompt();

  /// Disposes the controller permanently.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stop();
  }

  Future<void> _steerWithRefresh(String text) async {
    await _refreshPrompt();
    await Future<void>.sync(() => _steer(text));
  }

  Future<void> _refreshPrompt() async {
    final base = _baseSystemPrompt;
    if (base == null) return;
    var instructions = '';
    final loader = voiceInstructionsLoader;
    if (loader != null) {
      try {
        instructions = (await loader()).trim();
      } on Object catch (error) {
        logger?.call('[voice] VOICE.md load failed: $error');
      }
    }
    agent.state.systemPrompt = _composePrompt(base, instructions);
  }

  String _composePrompt(String base, String instructions) {
    final voice = voiceChatSubagentSystemPrompt.trimRight();
    final voiceMd = instructions.trim();
    final buffer = StringBuffer();
    if (base.trim().isNotEmpty) {
      buffer
        ..write(base.trimRight())
        ..write('\n\n');
    }
    buffer.write(voice);
    if (voiceMd.isNotEmpty) {
      buffer
        ..write('\n\n')
        ..write(voiceMd);
    }
    return buffer.toString();
  }

  void _restorePrompt() {
    final base = _baseSystemPrompt;
    _baseSystemPrompt = null;
    if (base != null) agent.state.systemPrompt = base;
  }

  Future<void> _disposeSession() async {
    final session = _session;
    final bridge = _bridge;
    _session = null;
    _bridge = null;
    await session?.dispose();
    await bridge?.dispose();
  }
}

/// Loads the current `VOICE.md` section through [env] for a voice host.
Future<String> Function() voiceMdLoader(ExecutionEnv env, {String? homeDir}) =>
    () => loadVoiceMdInstructions(env, homeDir: homeDir);
