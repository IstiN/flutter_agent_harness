import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// gh-2763 IT-5: the failed repetition payload is quarantined from every
/// model-bound projection — the next answer request's context and the
/// compaction summarization prompt — while the transcript itself keeps
/// the failed turn (display + session forensics).
void main() {
  const model = Model(
    id: 'test-model',
    api: 'test-api',
    provider: 'test-provider',
    baseUrl: 'https://example.test',
    contextWindow: 100000,
    maxTokens: 4096,
  );

  const canary = 'REPEAT-CANARY looping forever and ever ';

  AssistantMessage repeatFailure({List<ContentBlock> content = const []}) =>
      AssistantMessage(
        content: content,
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: Usage.zero,
        stopReason: StopReason.error,
        rawStopReason: 'repeat',
        errorMessage: 'Provider finish_reason: repeat',
        timestamp: DateTime.utc(2026),
      );

  List<AssistantMessageEvent> repeatTurn() {
    final partial = AssistantMessage(
      content: [const TextContent(text: canary)],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.error,
      timestamp: DateTime.utc(2026),
    );
    return [
      StartEvent(partial: partial),
      TextStartEvent(contentIndex: 0, partial: partial),
      TextDeltaEvent(contentIndex: 0, delta: canary, partial: partial),
      TextEndEvent(contentIndex: 0, content: canary, partial: partial),
      ErrorEvent(reason: StopReason.error, error: repeatFailure(content: partial.content)),
    ];
  }

  List<AssistantMessageEvent> textTurn(String text) {
    final empty = AssistantMessage(
      content: const [],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.utc(2026),
    );
    final done = AssistantMessage(
      content: [TextContent(text: text)],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.utc(2026),
    );
    return [
      StartEvent(partial: empty),
      TextStartEvent(contentIndex: 0, partial: empty),
      TextDeltaEvent(contentIndex: 0, delta: text, partial: done),
      DoneEvent(reason: StopReason.stop, message: done),
    ];
  }

  test('IT-5a: the next answer request carries no failed partial canary',
      () async {
    final contexts = <Context>[];
    final agent = Agent(
      model: model,
      streamFunction: (m, context, {cancelToken}) {
        contexts.add(context);
        final stream = AssistantMessageEventStream();
        if (contexts.length == 1) {
          for (final event in repeatTurn()) {
            stream.push(event);
          }
        } else {
          for (final event in textTurn('fresh answer')) {
            stream.push(event);
          }
        }
        stream.end();
        return stream;
      },
      toolExecutor: (_, _, _) async => ToolExecutionResult.text('unused'),
    );

    await agent.prompt('induce the loop');
    expect(
      (agent.state.messages.last as AssistantMessage).stopReason,
      StopReason.error,
      reason: 'the failed turn stays in the transcript',
    );
    expect(
      (agent.state.messages.last as AssistantMessage).rawStopReason,
      'repeat',
    );

    await agent.prompt('the real follow-up');

    expect(contexts, hasLength(2));
    for (final message in contexts[1].messages) {
      if (message is AssistantMessage) {
        for (final block in message.content) {
          if (block is TextContent) {
            expect(block.text, isNot(contains('REPEAT-CANARY')),
                reason: 'the failed repetition payload never re-enters '
                    'a model-bound request');
          }
        }
      }
    }
    // Prior committed history survives untouched.
    expect(
      contexts[1].messages.whereType<UserMessage>().length,
      2,
      reason: 'both real user prompts ride the second request',
    );
  });

  test('IT-5b: the summarization prompt never embeds the failed payload',
      () {
    final failed = AssistantMessage(
      content: [const TextContent(text: canary)],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.error,
      rawStopReason: 'repeat',
      errorMessage: 'Provider finish_reason: repeat',
      timestamp: DateTime.utc(2026),
    );
    final good = AssistantMessage(
      content: const [TextContent(text: 'a useful earlier answer')],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.utc(2026),
    );
    final conversation = serializeConversation([
      UserMessage.text('the question'),
      good,
      failed,
    ]);

    expect(conversation, contains('the question'));
    expect(conversation, contains('a useful earlier answer'));
    expect(
      conversation,
      isNot(contains('REPEAT-CANARY')),
      reason: 'the repetitive blocks never enter a compaction/summarization '
          'request',
    );
  });

  test('IT-5c: a healthy error turn (other class) still serializes — '
      'only the catalogued class is quarantined', () {
    final transportError = AssistantMessage(
      content: const [TextContent(text: 'partial before the socket died')],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.error,
      rawStopReason: null,
      errorMessage: 'SocketException: connection closed',
      timestamp: DateTime.utc(2026),
    );
    final conversation = serializeConversation([
      UserMessage.text('q'),
      transportError,
    ]);
    expect(conversation, contains('partial before the socket died'),
        reason: 'transport failures keep today\'s summarization shape');
  });
}
