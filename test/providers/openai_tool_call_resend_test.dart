import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'openai_completions_fixtures.dart';

void main() {
  test('relay re-send with a fresh id and empty arguments stays one tool call', () async {
    Map<String, Object?> chunk(Map<String, Object?> call) => {
      'id': 'chatcmpl-x',
      'choices': [
        {
          'delta': {
            'tool_calls': [call],
          },
        },
      ],
    };
    final body = sseBody([
      chunk({
        'id': 'call_a',
        'type': 'function',
        'function': {'name': 'bash', 'arguments': '{"command":"sleep 10"}'},
      }),
      chunk({
        'id': 'call_b',
        'type': 'function',
        'function': {'name': 'bash', 'arguments': ''},
      }),
      chunk({
        'id': 'call_c',
        'type': 'function',
        'function': {'name': 'bash', 'arguments': ''},
      }),
      {
        'id': 'chatcmpl-x',
        'choices': [
          {'delta': {}, 'finish_reason': 'tool_calls'},
        ],
      },
      'data: [DONE]\n\n',
    ]);
    final stream = streamOpenAICompletions(
      testModel,
      Context(messages: const [], tools: const []),
      const OpenAICompletionsOptions(apiKey: 'k'),
      sseClient(body),
    );
    final message = await stream.result;
    final calls = message.content.whereType<ToolCall>().toList();
    expect(calls, hasLength(1));
    expect(calls.single.name, 'bash');
    expect(calls.single.arguments['command'], 'sleep 10');
  });
}
