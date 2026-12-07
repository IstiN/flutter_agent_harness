import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// gh-2645 ask 3 — back-pressure in the harness's tool dispatcher: N
/// parallel calls of a media tool must queue on a small concurrency
/// budget instead of all starting at once. The budget is opt-in per tool
/// (`AgentTool.maxConcurrent`), enforced by the loop's parallel batch
/// executor; queued calls abort promptly when the run token cancels, so
/// Stop never waits behind a queue it asked to abandon.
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

  List<AssistantMessageEvent> toolTurn(List<ToolCall> calls) {
    final empty = assistant(const [], StopReason.stop);
    final partial = assistant(calls, StopReason.toolUse);
    final events = <AssistantMessageEvent>[StartEvent(partial: empty)];
    for (var i = 0; i < calls.length; i++) {
      events
        ..add(ToolCallStartEvent(contentIndex: i, partial: empty))
        ..add(
          ToolCallEndEvent(
            contentIndex: i,
            toolCall: calls[i],
            partial: partial,
          ),
        );
    }
    events.add(DoneEvent(reason: StopReason.toolUse, message: partial));
    return events;
  }

  /// One tool turn, then a plain text turn on the next provider call so
  /// the run ends cleanly after one batch.
  StreamFunction singleToolTurn(List<ToolCall> calls) {
    var first = true;
    return (model, context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      if (first) {
        first = false;
        for (final event in toolTurn(calls)) {
          stream.push(event);
        }
      } else {
        final empty = assistant(const [], StopReason.stop);
        final partial = assistant([TextContent(text: 'done')], StopReason.stop);
        stream
          ..push(StartEvent(partial: empty))
          ..push(TextStartEvent(contentIndex: 0, partial: partial))
          ..push(
            TextDeltaEvent(contentIndex: 0, delta: 'done', partial: partial),
          )
          ..push(DoneEvent(reason: StopReason.stop, message: partial));
      }
      stream.end();
      return stream;
    };
  }

  test('maxConcurrent: 2 queues the 3rd/4th parallel calls', () async {
    final running = <String>{};
    var peak = 0;
    final started = <String, Completer<void>>{};
    final releases = <String, Completer<void>>{};
    Completer<void> release(String id) =>
        releases.putIfAbsent(id, Completer.new);
    // The a→gate→c chain crosses supervision microtasks; poll instead of
    // assuming the chain drained synchronously.
    Future<void> waitForStarted(String id) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (started[id] == null) {
        if (DateTime.now().isAfter(deadline)) {
          throw StateError('call $id never started');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    final stream = agentLoop(
      prompts: [UserMessage.text('probe all')],
      context: Context(
        messages: [],
        tools: [
          AgentTool(
            name: 'probe',
            description: 'probe',
            parameters: const {},
            maxConcurrent: 2,
            // Never invoked: the loop routes through the toolExecutor
            // below; only the maxConcurrent DECLARATION is consulted.
            execute: (arguments, cancelToken, onUpdate) =>
                throw StateError('unreachable'),
          ),
        ],
      ),
      config: AgentLoopConfig(model: model),
      streamFunction: singleToolTurn([
        for (final id in ['a', 'b', 'c', 'd'])
          ToolCall(id: 'call-$id', name: 'probe', arguments: {'id': id}),
      ]),
      toolExecutor: (toolCall, cancelToken, onUpdate) async {
        // The executor is the loop-level seam; the gate must wrap IT, so
        // route through the same bookkeeping the AgentTool.execute above
        // carries. The loop consults the registered AgentTool's
        // maxConcurrent; this executor stands in for its callback.
        final id = toolCall.arguments['id'] as String;
        running.add(id);
        peak = peak > running.length ? peak : running.length;
        started.putIfAbsent(id, Completer.new).complete();
        await release(id).future;
        running.remove(id);
        return ToolExecutionResult.text('$id done');
      },
    );

    final eventsFuture = stream.toList();
    await waitForStarted('a');
    await waitForStarted('b');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(running, {'a', 'b'}, reason: 'cap holds before any release');
    expect(peak, 2, reason: 'c and d must be queued, not started');

    release('a').complete();
    await waitForStarted('c');
    expect(
      running.contains('c'),
      isTrue,
      reason: 'FIFO: c takes the freed slot',
    );

    release('b').complete();
    release('c').complete();
    await waitForStarted('d');
    release('d').complete();

    final events = await eventsFuture.timeout(const Duration(seconds: 10));
    expect(peak, 2, reason: 'the budget must never be exceeded');
    expect(events.whereType<ToolExecutionEndEvent>().length, 4);
    final results = (await stream.result)
        .whereType<ToolResultMessage>()
        .map((m) => (m.content.first as TextContent).text)
        .toSet();
    expect(results, {'a done', 'b done', 'c done', 'd done'});
  });

  test('a tool without maxConcurrent keeps the unbounded default', () async {
    final running = <String>{};
    var peak = 0;
    final allStarted = Completer<void>();
    var startedCount = 0;

    final stream = agentLoop(
      prompts: [UserMessage.text('probe all')],
      context: Context(
        messages: [],
        tools: [
          AgentTool(
            name: 'probe',
            description: 'probe',
            parameters: const {},
            // No maxConcurrent: the unbounded parallel default.
            execute: (arguments, cancelToken, onUpdate) =>
                throw StateError('unreachable'),
          ),
        ],
      ),
      config: AgentLoopConfig(model: model),
      streamFunction: singleToolTurn([
        for (final id in ['a', 'b', 'c'])
          ToolCall(id: 'call-$id', name: 'probe', arguments: {'id': id}),
      ]),
      toolExecutor: (toolCall, cancelToken, onUpdate) async {
        running.add(toolCall.arguments['id'] as String);
        peak = peak > running.length ? peak : running.length;
        startedCount++;
        if (startedCount == 3) allStarted.complete();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        running.remove(toolCall.arguments['id'] as String);
        return ToolExecutionResult.text('done');
      },
    );

    await allStarted.future.timeout(const Duration(seconds: 5));
    expect(peak, 3, reason: 'no cap declared — all three run at once');
    await stream.toList().timeout(const Duration(seconds: 10));
  });

  test('Stop while queued aborts the queued calls promptly', () async {
    final source = CancelTokenSource();
    final firstStarted = Completer<void>();

    final stream = agentLoop(
      prompts: [UserMessage.text('probe all')],
      context: Context(
        messages: [],
        tools: [
          AgentTool(
            name: 'probe',
            description: 'probe',
            parameters: const {},
            maxConcurrent: 1,
            execute: (arguments, cancelToken, onUpdate) =>
                throw StateError('unreachable'),
          ),
        ],
      ),
      config: AgentLoopConfig(model: model),
      streamFunction: singleToolTurn([
        for (final id in ['a', 'b', 'c'])
          ToolCall(id: 'call-$id', name: 'probe', arguments: {'id': id}),
      ]),
      toolExecutor: (toolCall, cancelToken, onUpdate) {
        // Ignores the token AND never completes — the worst case.
        firstStarted.complete();
        return Completer<ToolExecutionResult>().future;
      },
      cancelToken: source.token,
      cancelTokenSource: source,
    );

    final eventsFuture = stream.toList();
    await firstStarted.future;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    source.cancel();

    final events = await eventsFuture.timeout(
      const Duration(seconds: 10),
      onTimeout: () =>
          throw StateError('gh-2645: queued calls pinned the loop after Stop'),
    );
    final ends = events.whereType<ToolExecutionEndEvent>().toList();
    expect(ends, hasLength(3), reason: 'running + 2 queued calls all settle');
    for (final end in ends) {
      expect(end.isError, isTrue, reason: '${end.toolName} was abandoned');
    }
    final texts = (await stream.result)
        .whereType<ToolResultMessage>()
        .map((m) => (m.content.first as TextContent).text)
        .toList();
    for (final text in texts) {
      expect(text, contains('aborted'));
    }
    expect(
      (await stream.result).whereType<AssistantMessage>().last.stopReason,
      StopReason.aborted,
    );
  });
}
