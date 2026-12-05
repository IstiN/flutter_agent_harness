// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/apps/js_app_engine.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'agent_service.dart';

extension AgentServiceRuns on AgentService {
  /// LLM completion for host features (the `jsr.fa.llm*` bridge in JS apps).
  /// Runs on a throwaway agent with no tools, so it never touches the session
  /// transcript. `system` messages are folded into the system prompt; `user`
  /// and `assistant` messages become the conversation, which should end with
  /// a user message. When [onDelta] is given, streamed text deltas are
  /// forwarded as they arrive.
  Future<String> completeOnce(
    List<FaLlmMessage> messages, {
    void Function(String delta)? onDelta,
  }) async {
    final model = this.agent.state.model;
    // gh-2640 AC1: the placeholder boot shape must never produce a network
    // request on any path — JS-app and subagent features ride this handler,
    // so the doomed pre-sign-in request is refused here too (fail fast
    // with the same localized message the chat send guard uses). The live
    // shape comes from [liveConnectionConfig] — the same single
    // construction the send guard checks, so the two guards cannot drift.
    if (isPlaceholderConnection(liveConnectionConfig(this))) {
      throw StateError(noProviderConnectedMessage());
    }
    final agent = Agent(
      model: model,
      systemPrompt: completeOnceSystemPrompt(messages),
      streamFunction: this.agent.streamFunction,
      toolRegistry: ToolRegistry(const []),
    );
    if (onDelta != null) {
      agent.subscribe((event, cancelToken) async {
        if (event case MessageUpdateEvent(
          assistantMessageEvent: TextDeltaEvent(:final delta),
        )) {
          onDelta(delta);
        }
      });
    }
    final conversation = completeOnceConversation(messages, model);
    if (conversation.isEmpty) {
      throw StateError('messages must include at least one user message');
    }
    await agent.promptMessages(conversation);
    return completeOnceText(agent.state.messages);
  }

  /// Starts one agent run and settles the UI state no matter how it ends.
  ///
  /// [startRun] is invoked LAZILY inside a try/catch: `Agent.prompt*` throws
  /// synchronously when a run is already active, and the composer calls the
  /// send methods unawaited — a synchronous escape would surface as an
  /// unhandled async error in the console (the "Uncaught Error" storm after
  /// a provider failure) instead of the error banner. Timeouts and async
  /// failures land in `catchError`, which always re-enables the UI.
  void runWithTimeout(Future<void> Function() startRun) {
    final Future<void> run;
    try {
      // Multi-day sessions: re-compose the prompt so the model sees
      // TODAY's date, not the session creation date.
      final config = this.config;
      if (config != null) {
        agent.state.systemPrompt = composeSystemPrompt(config);
      }
      armIdleWatchdog();
      run = startRun();
    } on Object catch (e) {
      idleWatchdog?.cancel();
      isStreaming = false;
      error = e is StateError ? e.message : e.toString();
      notify();
      return;
    }
    run.catchError((Object e) {
      idleWatchdog?.cancel();
      isStreaming = false;
      error = e.toString();
      // dispose() aborts an in-flight run — its error lands here after the
      // service is gone; notifying a disposed ChangeNotifier throws.
      if (disposed) return;
      notify();
    });
  }
}

/// The `completeOnce` system prompt: the host-app briefing plus every
/// `system` message the caller folded in.
String completeOnceSystemPrompt(List<FaLlmMessage> messages) {
  return [
    'You are a tiny assistant embedded inside a host '
        'application. Answer briefly and plainly; no markdown fences unless '
        'the caller asks for code.',
    for (final message in messages)
      if (message.role == 'system') message.content,
  ].join('\n\n');
}

/// The throwaway-agent conversation: `assistant` entries are rebuilt as
/// provider-identical [AssistantMessage]s, `user` entries as plain user
/// text, anything else dropped.
List<Message> completeOnceConversation(
  List<FaLlmMessage> messages,
  Model model,
) {
  return [
    for (final message in messages)
      if (message.role == 'assistant')
        AssistantMessage(
          content: [TextContent(text: message.content)],
          api: model.api,
          provider: model.provider,
          model: model.id,
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: DateTime.now(),
        )
      else if (message.role == 'user')
        UserMessage.text(message.content),
  ];
}

/// The completion text of a finished throwaway run: the last message's
/// text blocks. An empty final assistant message with an error surfaces
/// the error; anything else is `no completion returned`.
String completeOnceText(List<Message> messages) {
  final last = messages.lastOrNull;
  if (last is AssistantMessage) {
    final text = last.content
        .whereType<TextContent>()
        .map((b) => b.text)
        .join();
    if (text.isNotEmpty) return text;
    if (last.errorMessage != null) throw StateError(last.errorMessage!);
  }
  throw StateError('no completion returned');
}
