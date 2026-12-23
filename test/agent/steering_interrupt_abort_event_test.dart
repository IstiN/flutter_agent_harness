/// Issue #1923: a steering-interrupt abort is SELF-INFLICTED — the loop
/// cancels an unproductive provider attempt to deliver pending steering and
/// resubmits in the same run. Hosts must be able to tell that aborted stop
/// from a real failure: the loop flags it with a
/// [SteeringInterruptAbortEvent] emitted BEFORE the aborted
/// [MessageEndEvent].
library;

import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

const _model = Model(
  id: 'test-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: 100000,
  maxTokens: 4096,
);

AssistantMessage _assistant({
  List<ContentBlock> content = const [],
  StopReason stopReason = StopReason.stop,
  String? errorMessage,
}) {
  return AssistantMessage(
    content: content,
    api: 'test-api',
    provider: 'test-provider',
    model: 'test-model',
    usage: Usage.zero,
    stopReason: stopReason,
    errorMessage: errorMessage,
    timestamp: DateTime.utc(2026),
  );
}

AssistantMessageEventStream _hangingStream(
  CancelToken? cancelToken, {
  void Function()? onStarted,
}) {
  final stream = AssistantMessageEventStream();
  onStarted?.call();
  if (cancelToken != null) {
    unawaited(
      cancelToken.onCancel.then((_) {
        final aborted = _assistant(
          stopReason: StopReason.aborted,
          errorMessage: 'Request was aborted',
        );
        stream.push(ErrorEvent(reason: StopReason.aborted, error: aborted));
        stream.end();
      }),
    );
  }
  return stream;
}

List<AssistantMessageEvent> _textTurn(String text) {
  final empty = _assistant();
  final partial = _assistant(content: [TextContent(text: text)]);
  return [
    StartEvent(partial: empty),
    TextDeltaEvent(contentIndex: 0, delta: text, partial: partial),
    DoneEvent(reason: StopReason.stop, message: partial),
  ];
}

void main() {
  test('steering interrupt emits SteeringInterruptAbortEvent before the '
      'aborted MessageEnd', () async {
    final steering = StreamController<void>.broadcast(sync: true);
    final queue = <Message>[];
    var calls = 0;

    Future<List<Message>> drain() async =>
        queue.isEmpty ? const <Message>[] : [queue.removeAt(0)];

    AssistantMessageEventStream streamFunction(
      Model model,
      Context context, {
      CancelToken? cancelToken,
    }) {
      calls++;
      if (calls == 1) {
        return _hangingStream(
          cancelToken,
          onStarted: () {
            Timer(const Duration(milliseconds: 20), () {
              queue.add(UserMessage.text('steer now'));
              steering.add(null);
            });
          },
        );
      }
      final stream = AssistantMessageEventStream();
      for (final event in _textTurn('answered after steering')) {
        stream.push(event);
      }
      stream.end();
      return stream;
    }

    final runSource = CancelTokenSource();
    final run = agentLoop(
      prompts: [UserMessage.text('hi')],
      context: const Context(messages: []),
      config: AgentLoopConfig(
        model: _model,
        getSteeringMessages: drain,
        steeringNotifications: steering.stream,
        steeringStallWindow: () => const Duration(minutes: 5),
      ),
      streamFunction: streamFunction,
      toolExecutor: (_, _, _) async => ToolExecutionResult.text('unused'),
      cancelToken: runSource.token,
      cancelTokenSource: runSource,
    );

    final events = <AgentEvent>[];
    run.listen(events.add);
    await run.result.timeout(const Duration(seconds: 10));

    final abortIndex = events.indexWhere(
      (e) => e is SteeringInterruptAbortEvent,
    );
    expect(abortIndex, greaterThanOrEqualTo(0));
    final abortedEnd = events.indexWhere(
      (e) =>
          e is MessageEndEvent &&
          e.message is AssistantMessage &&
          (e.message as AssistantMessage).stopReason == StopReason.aborted,
    );
    expect(abortedEnd, greaterThan(abortIndex));
    // Exactly one interrupt for the one cancelled attempt.
    expect(
      events.whereType<SteeringInterruptAbortEvent>().length,
      1,
    );
    // The run still completes healthy after the resubmit.
    final lastAssistant =
        events.whereType<MessageEndEvent>().last.message as AssistantMessage;
    expect(lastAssistant.stopReason, StopReason.stop);
    await steering.close();
  });

  test('a user abort (esc) emits NO SteeringInterruptAbortEvent', () async {
    final runSource = CancelTokenSource();
    final steering = StreamController<void>.broadcast(sync: true);
    DateTime? cancelledAt;
    AssistantMessageEventStream streamFunction(
      Model model,
      Context context, {
      CancelToken? cancelToken,
    }) {
      return _hangingStream(
        cancelToken,
        onStarted: () {
          Timer(const Duration(milliseconds: 20), () {
            cancelledAt = DateTime.now();
            runSource.cancel();
          });
        },
      );
    }

    final run = agentLoop(
      prompts: [UserMessage.text('hi')],
      context: const Context(messages: []),
      config: AgentLoopConfig(
        model: _model,
        getSteeringMessages: () async => const <Message>[],
        steeringNotifications: steering.stream,
        steeringStallWindow: () => const Duration(minutes: 5),
      ),
      streamFunction: streamFunction,
      toolExecutor: (_, _, _) async => ToolExecutionResult.text('unused'),
      cancelToken: runSource.token,
      cancelTokenSource: runSource,
    );

    final events = <AgentEvent>[];
    run.listen(events.add);
    await run.result.timeout(const Duration(seconds: 10));

    expect(cancelledAt, isNotNull);
    expect(events.whereType<SteeringInterruptAbortEvent>(), isEmpty);
    final lastAssistant =
        events.whereType<MessageEndEvent>().last.message as AssistantMessage;
    expect(lastAssistant.stopReason, StopReason.aborted);
    await steering.close();
  });
}
