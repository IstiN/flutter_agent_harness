import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// gh-2645: the Stop button must unblock an in-flight tool call, not just
/// the next LLM step. The budget/stuck supervisor already races the run
/// token for supervised calls; the PLAIN path (supervision excluded for
/// the tool) awaits the executor future directly, so a tool that ignores
/// its [CancelToken] — heavy native decode, a wedged plugin — pins the
/// loop forever and the host UI spins on Stop. The plain path must race
/// the executor call against the run token too and report the call as
/// aborted as soon as cancellation lands; the orphan future's result is
/// discarded.
void main() {
  final model = Model(
    id: 'test-model',
    api: 'test-api',
    provider: 'test-provider',
    baseUrl: 'https://example.test',
    contextWindow: 100000,
    maxTokens: 4096,
  );

  AssistantMessage assistant(List<ContentBlock> content, StopReason reason) {
    return AssistantMessage(
      content: content,
      api: 'test-api',
      provider: 'test-provider',
      model: 'test-model',
      usage: Usage.zero,
      stopReason: reason,
      timestamp: DateTime.utc(2026),
    );
  }

  List<AssistantMessageEvent> toolTurn(ToolCall call) {
    final empty = assistant(const [], StopReason.stop);
    final partial = assistant([call], StopReason.toolUse);
    return [
      StartEvent(partial: empty),
      ToolCallStartEvent(contentIndex: 0, partial: empty),
      ToolCallEndEvent(contentIndex: 0, toolCall: call, partial: partial),
      DoneEvent(reason: StopReason.toolUse, message: partial),
    ];
  }

  /// Turn-queue fake: replays one scripted turn per provider call.
  StreamFunction scripted(List<List<AssistantMessageEvent>> turns) {
    var index = 0;
    return (model, context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      if (index < turns.length) {
        for (final event in turns[index++]) {
          stream.push(event);
        }
      }
      stream.end();
      return stream;
    };
  }

  test(
    'abort during a supervised in-flight tool call ends the run promptly',
    () async {
      final source = CancelTokenSource();
      final toolStarted = Completer<void>();

      final stream = agentLoop(
        prompts: [UserMessage.text('run the heavy tool')],
        context: Context(
          messages: [],
          tools: [
            Tool(name: 'heavy', description: 'heavy', parameters: const {}),
          ],
        ),
        config: AgentLoopConfig(model: model),
        streamFunction: scripted([
          toolTurn(ToolCall(id: 'call-1', name: 'heavy', arguments: const {})),
        ]),
        toolExecutor: (toolCall, cancelToken, _) {
          toolStarted.complete();
          return Completer<ToolExecutionResult>().future; // never completes
        },
        cancelToken: source.token,
        cancelTokenSource: source,
      );

      final eventsFuture = stream.toList();
      await toolStarted.future;
      source.cancel();

      final events = await eventsFuture.timeout(
        const Duration(seconds: 10),
        onTimeout: () => throw StateError(
          'gh-2645: run did not end after Stop — the in-flight tool call '
          'pinned the loop',
        ),
      );

      final toolEnd = events.whereType<ToolExecutionEndEvent>().single;
      expect(toolEnd.isError, isTrue, reason: 'the abandoned call is an error');

      final result = await stream.result;
      final toolResult = result.whereType<ToolResultMessage>().single;
      expect(
        (toolResult.content.first as TextContent).text,
        contains('aborted'),
      );
      expect(
        result.whereType<AssistantMessage>().last.stopReason,
        StopReason.aborted,
      );
    },
  );

  test(
    'abort during a PLAIN-path in-flight tool call ends the run promptly',
    () async {
      final source = CancelTokenSource();
      final toolStarted = Completer<void>();
      // Supervision excluded for this tool (the owner opted it out): the
      // call runs on the plain path with no budget clock to unblock it.
      final stuck = StuckToolConfig(excludeTools: ['heavy']);

      final stream = agentLoop(
        prompts: [UserMessage.text('run the heavy tool')],
        context: Context(
          messages: [],
          tools: [
            Tool(name: 'heavy', description: 'heavy', parameters: const {}),
          ],
        ),
        config: AgentLoopConfig(model: model, stuckTool: stuck),
        streamFunction: scripted([
          toolTurn(ToolCall(id: 'call-1', name: 'heavy', arguments: const {})),
        ]),
        toolExecutor: (toolCall, cancelToken, _) {
          toolStarted.complete();
          return Completer<ToolExecutionResult>().future; // never completes
        },
        cancelToken: source.token,
        cancelTokenSource: source,
      );

      final eventsFuture = stream.toList();
      await toolStarted.future;
      source.cancel();

      final events = await eventsFuture.timeout(
        const Duration(seconds: 10),
        onTimeout: () => throw StateError(
          'gh-2645: plain-path tool call pinned the loop after Stop',
        ),
      );

      final toolEnd = events.whereType<ToolExecutionEndEvent>().single;
      expect(toolEnd.isError, isTrue);
      final result = await stream.result;
      final toolResult = result.whereType<ToolResultMessage>().single;
      expect(
        (toolResult.content.first as TextContent).text,
        contains('aborted'),
      );
      expect(
        result.whereType<AssistantMessage>().last.stopReason,
        StopReason.aborted,
      );
    },
  );

  test(
    'a tool result that lands before the cancel still wins the race',
    () async {
      final source = CancelTokenSource();
      final stuck = StuckToolConfig(excludeTools: ['quick']);

      final stream = agentLoop(
        prompts: [UserMessage.text('quick tool')],
        context: Context(
          messages: [],
          tools: [
            Tool(name: 'quick', description: 'quick', parameters: const {}),
          ],
        ),
        config: AgentLoopConfig(model: model, stuckTool: stuck),
        streamFunction: scripted([
          toolTurn(ToolCall(id: 'call-1', name: 'quick', arguments: const {})),
          // Second turn: never reached — the run ends after one tool round
          // (maxTurns default) or continues; either way the tool result
          // must be the real one, not an aborted error.
          // Done: the loop ends normally after the completed call.
          (() {
            final empty = assistant(const [], StopReason.stop);
            final partial = assistant([
              TextContent(text: 'done'),
            ], StopReason.stop);
            return <AssistantMessageEvent>[
              StartEvent(partial: empty),
              TextStartEvent(contentIndex: 0, partial: partial),
              TextDeltaEvent(contentIndex: 0, delta: 'done', partial: partial),
              DoneEvent(reason: StopReason.stop, message: partial),
            ];
          })(),
        ]),
        toolExecutor: (toolCall, cancelToken, _) async {
          return ToolExecutionResult.text('${toolCall.name} result');
        },
        cancelToken: source.token,
        cancelTokenSource: source,
      );

      final events = await stream.toList().timeout(const Duration(seconds: 10));
      final toolEnd = events.whereType<ToolExecutionEndEvent>().single;
      expect(toolEnd.isError, isFalse);
      final toolResult = (await stream.result)
          .whereType<ToolResultMessage>()
          .single;
      expect((toolResult.content.first as TextContent).text, 'quick result');
      expect(source.token.isCancelled, isFalse);
    },
  );
}
