// gh-2895 UT-2 (AC2/E1/E2/E3): `StreamCallShape(disableThinking: true)`
// rides the zone into every catalog builder and lands as each dialect's
// own wire shape — provider-valid payloads, zero invalid enum values, and
// a clean no-op on the unwired thinking adapters (dial/copilot).

import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

import '../providers/copilot_test.dart' show FakeCopilotBackend;

final _utc = DateTime.utc(2026);

const _openAiSse =
    'data: {"id":"c1","choices":[{"delta":{"content":"ack"}}]}\n\n'
    'data: {"id":"c1","choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'
    'data: [DONE]\n\n';

String _anthropicSse() =>
    'event: message_start\ndata: ${jsonEncode({
      'type': 'message_start',
      'message': {
        'id': 'msg_1',
        'usage': {'input_tokens': 1, 'output_tokens': 1},
      },
    })}\n\n'
    'event: content_block_start\ndata: ${jsonEncode({
      'type': 'content_block_start',
      'index': 0,
      'content_block': {'type': 'text', 'text': ''},
    })}\n\n'
    'event: content_block_delta\ndata: ${jsonEncode({
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': 'ok'},
    })}\n\n'
    'event: message_stop\ndata: {"type":"message_stop"}\n\n';

String _googleSse() =>
    'data: ${jsonEncode({
      'candidates': [
        {
          'content': {
            'parts': [
              {'text': 'ok'},
            ],
            'role': 'model',
          },
          'finishReason': 'STOP',
        },
      ],
    })}\n\n';

Model _model(String kind, {required bool reasoning}) => Model(
  id: switch (kind) {
    'google-flash' => 'gemini-2.5-flash',
    'google-pro' => 'gemini-2.5-pro',
    'openai' => 'gpt-5.2',
    'zai' => 'glm-5.3-flash',
    'aiin' => 'aiin/aiin_flash',
    'anthropic' => 'claude-sonnet-4-5',
    _ => 'dial-model',
  },
  api: switch (kind) {
    'anthropic' => 'anthropic-messages',
    'google-flash' || 'google-pro' => 'google-generative-ai',
    _ => 'openai-completions',
  },
  provider: switch (kind) {
    'zai' => 'zai',
    'aiin' => 'aiin',
    'anthropic' => 'anthropic',
    'google-flash' || 'google-pro' => 'google',
    'openai' => 'openai',
    _ => 'dial',
  },
  baseUrl: switch (kind) {
    'zai' => 'https://api.z.ai/api/coding/paas/v4',
    'aiin' => 'https://api.aiin.by/v1',
    'anthropic' => 'https://api.anthropic.com',
    'google-flash' ||
    'google-pro' => 'https://generativelanguage.googleapis.com/v1beta',
    'openai' => 'https://api.openai.com/v1',
    _ => 'https://dial.core/api/v1',
  },
  reasoning: reasoning,
  thinkingLevel: reasoning ? 'high' : null,
  contextWindow: 200000,
  maxTokens: 16384,
);

Context _ctx({List<Message>? messages}) =>
    Context(messages: messages ?? [UserMessage.text('hi', timestamp: _utc)]);

/// Drives `providerStreamFunction([kind])` under the [shape] zone override
/// and returns the decoded outbound request body.
Future<Map<String, dynamic>> requestBody(
  String kind,
  Model model, {
  StreamCallShape? shape,
  List<Message>? messages,
}) async {
  final captured = <String>[];
  final sse = switch (kind) {
    'anthropic' => _anthropicSse(),
    'google-flash' || 'google-pro' => _googleSse(),
    _ => _openAiSse,
  };
  final client = http_testing.MockClient.streaming((request, body) async {
    captured.add(utf8.decode(await body.toBytes()));
    return http.StreamedResponse(
      Stream.value(utf8.encode(sse)),
      200,
      headers: {'content-type': 'text/event-stream'},
    );
  });
  final streamFunction = providerStreamFunction(
    switch (kind) {
      'google-flash' || 'google-pro' => 'google',
      'anthropic' => 'anthropic',
      'zai' => 'zai',
      'aiin' => 'aiin',
      'dial' => 'dial',
      _ => 'openai-completions',
    },
    'key',
    httpClient: client,
  );
  AssistantMessageEventStream invoke() =>
      streamFunction(model, _ctx(messages: messages));
  final events =
      await (shape == null
              ? invoke()
              : StreamCacheRouting.runWith(invoke, shape: shape))
          .toList();
  expect(
    events.whereType<ErrorEvent>(),
    isEmpty,
    reason: 'the scripted stream must complete cleanly',
  );
  expect(captured, hasLength(1));
  return jsonDecode(captured.single) as Map<String, dynamic>;
}

const _disable = StreamCallShape(disableThinking: true);

void main() {
  group('catalog call shape — disableThinking wire matrix (gh-2895 UT-2)', () {
    test('zai: thinking type disabled (AC1)', () async {
      final body = await requestBody(
        'zai',
        _model('zai', reasoning: true),
        shape: _disable,
      );
      expect(body['thinking'], {'type': 'disabled'});
      expect(body.containsKey('reasoning_effort'), isFalse);
    });

    test('openai: reasoning_effort clamps to low, never none (E2)', () async {
      final body = await requestBody(
        'openai',
        _model('openai', reasoning: true),
        shape: _disable,
      );
      expect(body['reasoning_effort'], 'low');
      expect(body.containsKey('thinking'), isFalse);
    });

    test('aiin: reasoning_effort none (AC2)', () async {
      final body = await requestBody(
        'aiin',
        _model('aiin', reasoning: true),
        shape: _disable,
      );
      expect(body['reasoning_effort'], 'none');
    });

    test('anthropic standalone: thinking disabled (AC2)', () async {
      final body = await requestBody(
        'anthropic',
        _model('anthropic', reasoning: true),
        shape: _disable,
      );
      expect(body['thinking'], {'type': 'disabled'});
    });

    test('anthropic history with thinking blocks keeps the pinned config '
        '(E1)', () async {
      // A hand-over-style replay: prior assistant turns carry signed
      // thinking blocks. Anthropic rejects `thinking: disabled` over such
      // history — the disable request must degrade to the options-silent
      // shape (the pinned level rides the budget ladder).
      final history = [
        UserMessage.text('plan', timestamp: _utc),
        AssistantMessage(
          content: [
            const ThinkingContent(
              thinking: 'draft',
              thinkingSignature: 'sig==',
            ),
            const TextContent(text: 'done'),
          ],
          api: 'anthropic-messages',
          provider: 'anthropic',
          model: 'claude-sonnet-4-5',
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: _utc,
        ),
        UserMessage.text('continue', timestamp: _utc),
      ];
      final body = await requestBody(
        'anthropic',
        _model('anthropic', reasoning: true),
        shape: _disable,
        messages: history,
      );
      final baseline = await requestBody(
        'anthropic',
        _model('anthropic', reasoning: true),
        messages: history,
      );
      expect(body['thinking'], baseline['thinking']);
      expect(body['thinking']['type'], 'enabled');
    });

    test('google flash: thinkingBudget 0 (E3)', () async {
      final body = await requestBody(
        'google-flash',
        _model('google-flash', reasoning: true),
        shape: _disable,
      );
      final config = body['generationConfig']['thinkingConfig'];
      expect(config, {'thinkingBudget': 0});
    });

    test('google 2.5 pro: thinkingBudget floors at 128 (E3)', () async {
      final body = await requestBody(
        'google-pro',
        _model('google-pro', reasoning: true),
        shape: _disable,
      );
      final config = body['generationConfig']['thinkingConfig'];
      expect(config, {'thinkingBudget': 128});
    });

    test(
      'dial: byte-identical payload with and without the disable shape',
      () async {
        final withShape = await requestBody(
          'dial',
          _model('dial', reasoning: true),
          shape: _disable,
        );
        final without = await requestBody(
          'dial',
          _model('dial', reasoning: true),
        );
        expect(withShape, without);
      },
    );

    test('copilot: the adapter ignores a disable shape in the zone '
        '(no-op)', () async {
      // The copilot adapter is not thinking-wired: even with the disable
      // shape installed, the outbound chat-completions body is
      // byte-identical to the no-shape call (FakeCopilotBackend capture;
      // no OAuth round-trip needed for the body claim).
      final model = Model(
        id: 'gpt-4o',
        api: 'copilot',
        provider: 'copilot',
        baseUrl: 'https://api.githubcopilot.com',
        reasoning: true,
        thinkingLevel: 'high',
        contextWindow: 200000,
        maxTokens: 16384,
      );
      final bodies = <String>[];
      Future<List<AssistantMessageEvent>> turn({required bool shape}) {
        final backend = FakeCopilotBackend()
          ..chatHandler = (request) async {
            bodies.add(request is http.Request ? request.body : '<none>');
            return http.StreamedResponse(
              Stream.value(utf8.encode(_openAiSse)),
              200,
              headers: {'content-type': 'text/event-stream'},
            );
          };
        Future<List<AssistantMessageEvent>> invoke() => streamCopilot(
          model,
          Context(messages: [UserMessage.text('hi', timestamp: _utc)]),
          CopilotOptions(githubToken: 'gh-1'),
          backend.client(),
        ).toList();
        return shape
            ? StreamCacheRouting.runWith(
                invoke,
                shape: const StreamCallShape(disableThinking: true),
              )
            : invoke();
      }

      await turn(shape: true);
      await turn(shape: false);
      expect(bodies, hasLength(2));
      expect(bodies[0], bodies[1]);
    });

    test('non-reasoning models ignore the disable request cleanly', () async {
      final body = await requestBody(
        'zai',
        _model('zai', reasoning: false),
        shape: _disable,
      );
      expect(body.containsKey('thinking'), isFalse);
      expect(body.containsKey('reasoning_effort'), isFalse);
    });
  });
}
