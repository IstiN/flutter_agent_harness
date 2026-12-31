/// Bridges the pure `VoiceChatBridge` contract to the ONE active [Agent].
library;

// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:typed_data';

import 'package:fa_voice/fa_voice.dart';

import '../agent/agent.dart';
import '../agent/agent_loop_events.dart';
import '../cancel_token.dart';
import '../types.dart';

/// Forwards voice transcripts into the host's steering path and exposes the
/// active agent's streamed text deltas to the voice session.
final class AgentVoiceChatBridge
    implements
        VoiceChatBridge,
        VoiceChatInterrupt,
        VoiceAudioChatBridge,
        VoiceContinuationChatBridge,
        VoiceChatPlayedTruncate {
  /// Creates a bridge over [agent].
  ///
  /// [steer] is the host's single active-session steering entry point (the
  /// CLI passes its attribution-aware steering, the app its service send /
  /// steer path). [attributionPrefix] is prepended to the voice transcript.
  AgentVoiceChatBridge({
    required this.agent,
    required FutureOr<void> Function(String text) steer,
    FutureOr<void> Function(
      Uint8List bytes, {
      required String filename,
      required String mimeType,
    })?
    steerAudio,
    FutureOr<void> Function(String text)? continueText,
    this.attributionPrefix = '[voice from user] ',
  }) : _steer = steer,
       _sterAudio = steerAudio,
       _continueText = continueText {
    _unsubscribe = agent.subscribe(_onEvent);
  }

  /// The active agent session.
  final Agent agent;

  /// Attribution added before the transcript.
  final String attributionPrefix;

  final FutureOr<void> Function(String text) _steer;
  final FutureOr<void> Function(
    Uint8List bytes, {
    required String filename,
    required String mimeType,
  })?
  _sterAudio;
  final FutureOr<void> Function(String text)? _continueText;
  final StreamController<String> _deltas = StreamController<String>.broadcast(
    sync: true,
  );
  final StreamController<void> _turnCompletes =
      StreamController<void>.broadcast(sync: true);
  late final void Function() _unsubscribe;
  var _disposed = false;

  /// True when the current agent run is being abandoned on behalf of a new
  /// voice turn (interrupt / user steer / continuation). Its trailing
  /// `MessageEndEvent`/`AgentEndEvent` must NOT complete the NEW turn:
  /// `VoiceLiveSession` resets its `_sawDelta` flag when it submits the new
  /// transcript, so an aborted run's empty end would be misread as
  /// "the voice model returned no answer" and return the turn to listening
  /// before the new answer starts.
  var _abortedRun = false;

  @override
  Stream<String> get assistantTextDeltas => _deltas.stream;

  @override
  Stream<void> get assistantTurnCompletes => _turnCompletes.stream;

  @override
  void truncatePlayedAssistant(String heard) {
    if (_disposed) return;
    final messages = List<Message>.of(agent.state.messages);
    var index = -1;
    for (var i = messages.length - 1; i >= 0; i--) {
      if (messages[i] is AssistantMessage) {
        index = i;
        break;
      }
    }
    if (index < 0) return;
    final message = messages[index] as AssistantMessage;
    final kept = heard.trim();
    final structural = message.content.where((block) => block is! TextContent);
    if (kept.isEmpty && structural.isEmpty) {
      // Nothing of the reply was ever played: the model never said it.
      messages.removeAt(index);
    } else {
      messages[index] = message.copyWith(
        content: [
          ...structural,
          if (kept.isNotEmpty) TextContent(text: kept),
        ],
      );
    }
    agent.state.messages = messages;
  }

  @override
  @override
  void interruptAssistant() {
    if (_disposed) return;
    if (agent.state.isStreaming) _abortedRun = true;
    agent.abort();
  }

  @override
  void steerUserText(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty || _disposed) return;
    // The host's voice steering aborts an in-flight run (the user cut in);
    // never let that aborted run's end complete the turn it just replaced.
    if (agent.state.isStreaming) _abortedRun = true;
    final payload =
        trimmed.startsWith('[voice ') ||
            trimmed.startsWith('[voice agent "') ||
            trimmed.startsWith('[agent message]') ||
            trimmed.startsWith('[system notice')
        ? trimmed
        : '$attributionPrefix$trimmed';
    unawaited(
      Future<void>.sync(() => _steer(payload)).catchError((Object _) {
        // The host's steering path reports its own errors; a failed steer
        // must not become an unhandled zone error from the audio callback.
      }),
    );
  }

  @override
  void continueUserText(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty || _disposed) return;
    if (agent.state.isStreaming) _abortedRun = true;
    final handler = _continueText;
    if (handler == null) {
      steerUserText(trimmed);
      return;
    }
    unawaited(
      Future<void>.sync(() => handler(trimmed)).catchError((Object _) {
        // The host reports its own continuation errors.
      }),
    );
  }

  @override
  Future<void> steerUserAudio(
    Uint8List audioBytes, {
    required String filename,
    required String mimeType,
  }) async {
    if (_disposed) return;
    final handler = _sterAudio;
    if (handler == null) {
      throw StateError('Direct audio messages are not wired for this bridge.');
    }
    await Future<void>.sync(
      () => handler(audioBytes, filename: filename, mimeType: mimeType),
    );
  }

  void _onEvent(AgentEvent event, CancelToken cancelToken) {
    if (event is MessageEndEvent) {
      // Ignore the tail of a run abandoned by interrupt/steer/continue.
      if (_abortedRun) return;
      // An assistant message that carries speakable text completes the
      // current speech segment BEFORE any tool calls run: a linking phrase
      // said right before a tool must reach TTS while the tool executes,
      // not after the whole agent run ends.
      final message = event.message;
      if (message is AssistantMessage &&
          message.content.whereType<TextContent>().any(
            (block) => block.text.trim().isNotEmpty,
          )) {
        if (!_turnCompletes.isClosed) _turnCompletes.add(null);
      }
      return;
    }
    if (event is AgentEndEvent) {
      if (_abortedRun) {
        _abortedRun = false;
        return;
      }
      if (!_turnCompletes.isClosed) _turnCompletes.add(null);
      return;
    }
    if (event is! MessageUpdateEvent) return;
    final inner = event.assistantMessageEvent;
    if (inner is TextDeltaEvent && inner.delta.isNotEmpty) {
      _deltas.add(inner.delta);
    }
  }

  /// Detaches from the agent and closes the delta stream.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _unsubscribe();
    await _deltas.close();
    await _turnCompletes.close();
  }
}
