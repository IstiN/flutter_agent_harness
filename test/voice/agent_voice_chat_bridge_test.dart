import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

Agent _agent(StreamFunction fn) => Agent(
  model: Model(
    id: 'voice-test',
    api: 'test',
    provider: 'test',
    baseUrl: 'https://example.com',
    contextWindow: 100000,
    maxTokens: 4096,
  ),
  systemPrompt: 'test',
  streamFunction: fn,
  toolRegistry: ToolRegistry(const []),
);

StreamFunction _textStream(String text) {
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    final partial = AssistantMessage(
      content: [TextContent(text: text)],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.now(),
    );
    stream.push(DoneEvent(reason: StopReason.stop, message: partial));
    stream.end();
    return stream;
  };
}

void main() {
  test('steerUserText forwards attributed text and ignores blanks', () async {
    final steered = <String>[];
    final bridge = AgentVoiceChatBridge(
      agent: _agent(_textStream('ok')),
      steer: (text) => steered.add(text),
    );
    bridge.steerUserText(' hello ');
    bridge.steerUserText('   ');
    bridge.steerUserText('[voice agent "dmtools"] привет');
    bridge.steerUserText('[voice interruption] продолжай');
    await Future<void>.delayed(Duration.zero);
    expect(steered, [
      '[voice from user] hello',
      '[voice agent "dmtools"] привет',
      '[voice interruption] продолжай',
    ]);
    await bridge.dispose();
    bridge.steerUserText('after dispose');
    await Future<void>.delayed(Duration.zero);
    expect(steered, [
      '[voice from user] hello',
      '[voice agent "dmtools"] привет',
      '[voice interruption] продолжай',
    ]);
  });

  test(
    'steer errors do not escape and custom attribution is honored',
    () async {
      final bridge = AgentVoiceChatBridge(
        agent: _agent(_textStream('ok')),
        steer: (text) => throw StateError('host failed $text'),
        attributionPrefix: '',
      );
      bridge.steerUserText('x');
      await Future<void>.delayed(Duration.zero);
      await bridge.dispose();
    },
  );

  test('assistant text deltas stream from the active agent', () async {
    final agent = _agent((model, context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      final partial = AssistantMessage(
        content: [TextContent(text: 'hi')],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: DateTime.now(),
      );
      stream.push(StartEvent(partial: partial));
      stream.push(
        TextDeltaEvent(contentIndex: 0, delta: 'hi', partial: partial),
      );
      stream.push(DoneEvent(reason: StopReason.stop, message: partial));
      stream.end();
      return stream;
    });
    final bridge = AgentVoiceChatBridge(agent: agent, steer: (_) {});
    final deltas = <String>[];
    final sub = bridge.assistantTextDeltas.listen(deltas.add);
    var completes = 0;
    final doneSub = bridge.assistantTurnCompletes.listen((_) => completes++);
    await agent.prompt('go');
    await Future<void>.delayed(Duration.zero);
    expect(deltas, contains('hi'));
    expect(completes, greaterThanOrEqualTo(1));
    await sub.cancel();
    await doneSub.cancel();
    await bridge.dispose();
  });
  test('steerUserAudio forwards bytes to the host audio callback', () async {
    final calls = <(List<int>, String, String)>[];
    final bridge = AgentVoiceChatBridge(
      agent: _agent(_textStream('ok')),
      steer: (_) {},
      steerAudio: (bytes, {required filename, required mimeType}) {
        calls.add((bytes.toList(), filename, mimeType));
      },
    );
    await bridge.steerUserAudio(
      Uint8List.fromList([7, 8]),
      filename: 'v.m4a',
      mimeType: 'audio/mp4',
    );
    expect(calls, hasLength(1));
    expect(calls.single.$1, [7, 8]);
    expect(calls.single.$2, 'v.m4a');
    expect(calls.single.$3, 'audio/mp4');
    await bridge.dispose();
  });

  test('a linking phrase completes before its tool call runs', () async {
    var completes = 0;
    var completesBeforeTool = -1;
    final tool = AgentTool(
      name: 'ping',
      label: 'ping',
      description: 'ping',
      execute: (args, cancelToken, onUpdate) async {
        completesBeforeTool = completes;
        return ToolExecutionResult.text('pong');
      },
    );
    final agent = Agent(
      model: Model(
        id: 'voice-test',
        api: 'test',
        provider: 'test',
        baseUrl: 'https://example.com',
        contextWindow: 100000,
        maxTokens: 4096,
      ),
      systemPrompt: 'test',
      toolRegistry: ToolRegistry([tool]),
      streamFunction: (model, context, {cancelToken}) {
        final stream = AssistantMessageEventStream();
        final hasToolResult = context.messages.any(
          (m) => m is ToolResultMessage,
        );
        if (!hasToolResult) {
          const call = ToolCall(id: 'c1', name: 'ping', arguments: {});
          final partial = AssistantMessage(
            content: [
              TextContent(text: 'Let me check that real quick.'),
              call,
            ],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage.zero,
            stopReason: StopReason.toolUse,
            timestamp: DateTime.now(),
          );
          stream
            ..push(StartEvent(partial: partial))
            ..push(
              TextDeltaEvent(
                contentIndex: 0,
                delta: 'Let me check that real quick.',
                partial: partial,
              ),
            )
            ..push(
              ToolCallEndEvent(
                contentIndex: 1,
                toolCall: call,
                partial: partial,
              ),
            )
            ..push(DoneEvent(reason: StopReason.toolUse, message: partial));
        } else {
          final partial = AssistantMessage(
            content: [TextContent(text: 'Done.')],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage.zero,
            stopReason: StopReason.stop,
            timestamp: DateTime.now(),
          );
          stream
            ..push(StartEvent(partial: partial))
            ..push(
              TextDeltaEvent(contentIndex: 0, delta: 'Done.', partial: partial),
            )
            ..push(DoneEvent(reason: StopReason.stop, message: partial));
        }
        stream.end();
        return stream;
      },
    );
    final bridge = AgentVoiceChatBridge(agent: agent, steer: (_) {});
    final sub = bridge.assistantTurnCompletes.listen((_) => completes++);
    await agent.prompt('go');
    await Future<void>.delayed(Duration.zero);
    expect(completesBeforeTool, greaterThanOrEqualTo(1));
    expect(completes, greaterThanOrEqualTo(2));
    await sub.cancel();
    await bridge.dispose();
  });
  test('an aborted (interrupted) run does not complete the new turn', () async {
    var calls = 0;
    final abortedPartial = AssistantMessage(
      content: [TextContent(text: 'partial answer')],
      api: 'test',
      provider: 'test',
      model: 'voice-test',
      usage: Usage.zero,
      stopReason: StopReason.aborted,
      timestamp: DateTime.now(),
    );
    final agent = _agent((model, context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      if (calls++ == 0) {
        stream.push(StartEvent(partial: abortedPartial));
        stream.push(
          TextDeltaEvent(
            contentIndex: 0,
            delta: 'partial answer',
            partial: abortedPartial,
          ),
        );
        unawaited(
          cancelToken!.onCancel.then((_) {
            stream.push(
              ErrorEvent(reason: StopReason.aborted, error: abortedPartial),
            );
            stream.end();
          }),
        );
        return stream;
      }
      final partial = AssistantMessage(
        content: [TextContent(text: 'fresh answer')],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: DateTime.now(),
      );
      stream
        ..push(StartEvent(partial: partial))
        ..push(
          TextDeltaEvent(
            contentIndex: 0,
            delta: 'fresh answer',
            partial: partial,
          ),
        )
        ..push(DoneEvent(reason: StopReason.stop, message: partial))
        ..end();
      return stream;
    });
    final bridge = AgentVoiceChatBridge(
      agent: agent,
      steer: (_) {},
      continueText: (_) => agent.abort(),
    );
    var completes = 0;
    final deltas = <String>[];
    final doneSub = bridge.assistantTurnCompletes.listen((_) => completes++);
    final deltaSub = bridge.assistantTextDeltas.listen(deltas.add);

    final first = agent.prompt('first');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(agent.state.isStreaming, isTrue);
    bridge.continueUserText('cut in');
    await first;
    await Future<void>.delayed(Duration.zero);
    expect(completes, 0, reason: 'aborted run has no completion');
    expect(deltas, isNot(contains('fresh answer')));

    // The next real run still completes normally.
    await agent.prompt('second');
    await Future<void>.delayed(Duration.zero);
    expect(completes, greaterThan(0));
    expect(deltas, contains('fresh answer'));

    await doneSub.cancel();
    await deltaSub.cancel();
    await bridge.dispose();
  });

  test('C5 — truncatePlayedAssistant keeps only the heard part in history', () async {
    AssistantMessage assistant(String text) => AssistantMessage(
      content: [TextContent(text: text)],
      api: 'test',
      provider: 'test',
      model: 'voice-test',
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.now(),
    );
    final agent = _agent(_textStream('ok'))..state.messages = [
      UserMessage(content: [TextContent(text: 'hi')], timestamp: DateTime.now()),
      assistant('Первое предложение. Второе предложение.'),
    ];
    final bridge = AgentVoiceChatBridge(agent: agent, steer: (_) {});
    bridge.truncatePlayedAssistant('Первое предложение.');
    final last = agent.state.messages.last as AssistantMessage;
    expect(
      last.content.whereType<TextContent>().map((block) => block.text).join(),
      'Первое предложение.',
    );
    // Nothing heard: the model never said the message at all.
    bridge.truncatePlayedAssistant('');
    expect(agent.state.messages.whereType<AssistantMessage>(), isEmpty);
    await bridge.dispose();
  });
}
