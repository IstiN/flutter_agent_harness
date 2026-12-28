// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

const _testModel = Model(
  id: 'test-model',
  name: 'Test Model',
  api: 'openai-completions',
  provider: 'test',
  baseUrl: 'http://localhost',
  contextWindow: 64000,
  maxTokens: 4096,
);

AssistantMessage _partialWithToolCall(
  String id,
  String name,
  Map<String, dynamic> args,
) => AssistantMessage(
  content: [ToolCall(id: id, name: name, arguments: args)],
  api: _testModel.api,
  provider: _testModel.provider,
  model: _testModel.id,
  usage: Usage.zero,
  stopReason: StopReason.toolUse,
  timestamp: DateTime.utc(2026, 12, 28, 9, 18),
);

AssistantMessage _textReply(String text) => AssistantMessage(
  content: [TextContent(text: text)],
  api: _testModel.api,
  provider: _testModel.provider,
  model: _testModel.id,
  usage: Usage.zero,
  stopReason: StopReason.stop,
  timestamp: DateTime.utc(2026, 12, 28, 9, 18, 5),
);

void main() {
  test(
    'multi-delta streaming tool call keeps one stable id and one view row',
    () async {
      var turn = 0;
      AssistantMessageEventStream streamFn(
        Model model,
        Context context, {
        CancelToken? cancelToken,
      }) {
        turn++;
        final stream = AssistantMessageEventStream();
        Future<void>.microtask(() {
          if (turn == 1) {
            final empty = AssistantMessage(
              content: const [],
              api: model.api,
              provider: model.provider,
              model: model.id,
              usage: Usage.zero,
              stopReason: StopReason.stop,
              timestamp: DateTime.utc(2026, 12, 28, 9, 18),
            );
            stream.push(StartEvent(partial: empty));
            stream.push(
              ToolCallStartEvent(
                contentIndex: 0,
                partial: _partialWithToolCall('call_01a2bbf1', 'bash', const {}),
              ),
            );
            for (var i = 0; i < 6; i++) {
              stream.push(
                ToolCallDeltaEvent(
                  contentIndex: 0,
                  delta: 'x',
                  partial: _partialWithToolCall(
                    'call_01a2bbf1',
                    'bash',
                    const {},
                  ),
                ),
              );
            }
            final complete = _partialWithToolCall('call_01a2bbf1', 'bash', {
              'command': 'echo ok',
            });
            stream.push(
              ToolCallEndEvent(
                contentIndex: 0,
                toolCall: complete.content.first as ToolCall,
                partial: complete,
              ),
            );
            stream.push(DoneEvent(reason: StopReason.toolUse, message: complete));
          } else {
            final reply = _textReply('done');
            stream.push(StartEvent(partial: reply));
            stream.push(DoneEvent(reason: StopReason.stop, message: reply));
          }
          stream.end();
        });
        return stream;
      }

      final agent = Agent(
        model: _testModel,
        streamFunction: streamFn,
        tools: const [
          Tool(
            name: 'bash',
            description: 'run bash',
            parameters: {'type': 'object'},
          ),
        ],
        toolExecutor: (call, cancel, onUpdate) async =>
            ToolExecutionResult.text('ok'),
      );

      final projector = AgentViewProjector(sessionId: 's1');
      final seenUpdateIds = <String>{};
      agent.subscribe((event, _) {
        projector.applyEvent(event);
        if (event is MessageUpdateEvent) {
          for (final b in event.message.content) {
            if (b is ToolCall) seenUpdateIds.add(b.id);
          }
        }
      });

      await agent.prompt('run bash');
      await agent.waitForIdle();

      expect(seenUpdateIds, equals({'call_01a2bbf1'}));
      final toolRows = projector.items
          .where((item) => item.role == AgentViewRole.tool)
          .toList();
      expect(toolRows, hasLength(1));
      expect(toolRows.single.id, 'tool-call_01a2bbf1');
    },
  );

  test(
    'colliding tool call id stamps consistently to <id>_2 across all deltas',
    () async {
      var turn = 0;
      AssistantMessageEventStream streamFn(
        Model model,
        Context context, {
        CancelToken? cancelToken,
      }) {
        turn++;
        final stream = AssistantMessageEventStream();
        Future<void>.microtask(() {
          if (turn == 1) {
            final empty = AssistantMessage(
              content: const [],
              api: model.api,
              provider: model.provider,
              model: model.id,
              usage: Usage.zero,
              stopReason: StopReason.stop,
              timestamp: DateTime.utc(2026, 12, 28, 9, 18),
            );
            stream.push(StartEvent(partial: empty));
            for (var i = 0; i < 4; i++) {
              stream.push(
                ToolCallDeltaEvent(
                  contentIndex: 0,
                  delta: 'y',
                  partial: _partialWithToolCall('call_dup', 'bash', const {}),
                ),
              );
            }
            final complete = _partialWithToolCall('call_dup', 'bash', {
              'command': 'echo 2',
            });
            stream.push(DoneEvent(reason: StopReason.toolUse, message: complete));
          } else {
            final reply = _textReply('done 2');
            stream.push(StartEvent(partial: reply));
            stream.push(DoneEvent(reason: StopReason.stop, message: reply));
          }
          stream.end();
        });
        return stream;
      }

      final priorAssistant = _partialWithToolCall('call_dup', 'bash', {
        'command': 'echo 1',
      });
      final priorResult = ToolResultMessage(
        toolCallId: 'call_dup',
        toolName: 'bash',
        content: const [TextContent(text: '1')],
        isError: false,
        timestamp: DateTime.utc(2026, 12, 28, 9, 17),
      );
      final agent = Agent(
        model: _testModel,
        streamFunction: streamFn,
        tools: const [
          Tool(
            name: 'bash',
            description: 'run bash',
            parameters: {'type': 'object'},
          ),
        ],
        toolExecutor: (call, cancel, onUpdate) async =>
            ToolExecutionResult.text('2'),
      );
      agent.state.messages = [
        UserMessage.text('first'),
        priorAssistant,
        priorResult,
      ];

      final projector = AgentViewProjector(sessionId: 's2')
        ..loadMessages(agent.state.messages);
      final seenUpdateIds = <String>{};
      agent.subscribe((event, _) {
        projector.applyEvent(event);
        if (event is MessageUpdateEvent) {
          for (final b in event.message.content) {
            if (b is ToolCall) seenUpdateIds.add(b.id);
          }
        }
      });

      await agent.prompt('second');
      await agent.waitForIdle();

      expect(seenUpdateIds, equals({'call_dup_2'}));
      final toolRows = projector.items
          .where((item) => item.role == AgentViewRole.tool)
          .toList();
      expect(toolRows.map((r) => r.id).toList(), [
        'tool-call_dup',
        'tool-call_dup_2',
      ]);
    },
  );
}
