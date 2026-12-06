// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2653 REG-PROV golden-payload suite for provider-safe tool naming,
// split out of openai_completions_test.dart for the gh-1232 whole-tree loc
// ceiling (gh-2653 rework). The pure-codec units live in
// openai_tool_name_codec_test.dart; these pin the adapter's request bytes.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

import 'openai_completions_fixtures.dart';

void main() {
  // ── gh-2653 REG-PROV: provider-safe tool naming (recorded-payload layer)
  //
  // The observed transcript failure: `Function at index 18 has an invalid
  // name: "outlook.read_current_item". Only a-z, A-Z, 0-9, underscores, and
  // dashes are allowed.` These tests pin the golden request payloads: dotted
  // canonical ids serialize to `fah1_…` aliases across definitions, history
  // and optional result names; every non-name field is preserved; already-
  // safe tools are byte-identical; collisions fail BEFORE HTTP.
  group('gh-2653 provider-safe tool names', () {
    const outlookTools = [
      Tool(
        name: 'outlook.read_current_item',
        description: 'Read the currently open mail item.',
        parameters: {'type': 'object', 'properties': <String, dynamic>{}},
      ),
      Tool(
        name: 'outlook.read_attachment',
        description: 'Read one attachment of the open item.',
        parameters: {'type': 'object', 'properties': <String, dynamic>{}},
      ),
      Tool(
        name: 'outlook.insert_draft_body',
        description: 'Replace the open compose draft body.',
        parameters: {'type': 'object', 'properties': <String, dynamic>{}},
      ),
      Tool(
        name: 'read_file',
        description: 'Safe legacy tool.',
        parameters: {'type': 'object', 'properties': <String, dynamic>{}},
      ),
    ];

    Future<Map<String, dynamic>> capturedBody(
      Context context, {
      Model? model,
    }) async {
      Map<String, dynamic>? body;
      var calls = 0;
      final client = http_testing.MockClient.streaming((
        request,
        requestBody,
      ) async {
        calls++;
        body = jsonDecode(
          await requestBody.bytesToString(),
        ) as Map<String, dynamic>;
        return http.StreamedResponse(Stream.value(utf8.encode(okSse)), 200);
      });
      final stream = streamOpenAICompletions(
        model ?? testModel,
        context,
        const OpenAICompletionsOptions(apiKey: '[REDACTED:Sensitive-Value]'),
        client,
      );
      await stream.result;
      expect(calls, 1, reason: 'exactly one HTTP request expected');
      return body!;
    }

    /// Endpoint dialect that requires the optional tool-result `name`
    /// (the compat path the history plan must cover too).
    final testModelWithResultNames = Model(
      id: 'gpt-4o-mini',
      name: 'GPT-4o mini',
      api: 'openai-completions',
      provider: 'openai',
      baseUrl: 'https://api.openai.com/v1',
      contextWindow: 128000,
      maxTokens: 16384,
      compat: const OpenAICompletionsCompat(requiresToolResultName: true),
    );

    List<String> definitionNames(Map<String, dynamic> body) => [
      for (final t in (body['tools'] as List<dynamic>? ?? const <dynamic>[]))
        (((t as Map<String, dynamic>)['function']
                as Map<String, dynamic>)['name'])
            as String,
    ];

    List<dynamic> messagesOf(Map<String, dynamic> body) =>
        body['messages'] as List<dynamic>;

    test('REG-PROV-1: definitions carry the exact aliases; non-name fields '
        'unchanged; safe tools byte-identical', () async {
      final body = await capturedBody(
        Context(tools: outlookTools, messages: const []),
      );
      expect(definitionNames(body), [
        'fah1_outlook_dread_ucurrent_uitem',
        'fah1_outlook_dread_uattachment',
        'fah1_outlook_dinsert_udraft_ubody',
        'read_file',
      ]);
      final definitions = body['tools'] as List<dynamic>;
      // Every non-name payload field is untouched.
      final third =
          (definitions[2] as Map<String, dynamic>)['function']
              as Map<String, dynamic>;
      expect(third['description'], 'Replace the open compose draft body.');
      expect(third['parameters'], {
        'type': 'object',
        'properties': <String, dynamic>{},
      });
      // Every serialized name matches the observed provider grammar — the
      // recorded index-18 rejection can no longer fire.
      final grammar = RegExp(r'^[A-Za-z0-9_-]+$');
      for (final name in definitionNames(body)) {
        expect(grammar.hasMatch(name), isTrue, reason: name);
      }
    });

    test('UT-HIST-1: pre-fix dotted history replays as aliases across '
        'tool_calls and optional result names in ONE plan; ids/args/results '
        'and canonical in-memory objects unchanged', () async {
      final call = const ToolCall(
        id: 'call_1',
        name: 'outlook.read_current_item',
        arguments: {'maxChars': 2000},
      );
      final body = await capturedBody(
        Context(
          messages: [
            AssistantMessage(
              content: [call],
              api: 'openai-completions',
              provider: 'openai',
              model: 'gpt-4o-mini',
              usage: Usage.zero,
              stopReason: StopReason.toolUse,
              timestamp: DateTime.utc(2026),
            ),
            ToolResultMessage(
              toolCallId: 'call_1',
              toolName: 'outlook.read_current_item',
              content: const [TextContent(text: 'subject: hi')],
              isError: false,
              timestamp: DateTime.utc(2026),
            ),
          ],
          tools: outlookTools,
        ),
      );
      // Assistant history: alias + unchanged id and arguments.
      final assistant = messagesOf(body)[0] as Map<String, dynamic>;
      final wireCalls = assistant['tool_calls'] as List<dynamic>;
      final wireCall = wireCalls.single as Map<String, dynamic>;
      expect(
        ((wireCall['function'] as Map<String, dynamic>)['name']),
        'fah1_outlook_dread_ucurrent_uitem',
      );
      expect(wireCall['id'], 'call_1');
      expect(
        (wireCall['function'] as Map<String, dynamic>)['arguments'],
        jsonEncode({'maxChars': 2000}),
      );
      // Optional tool-result name (compat.requiresToolResultName models).
      final result = messagesOf(body)[1] as Map<String, dynamic>;
      if (result.containsKey('name')) {
        expect(
          result['name'],
          'fah1_outlook_dread_ucurrent_uitem',
          reason:
              'when the compat requires the result name, it rides the '
              'same plan as definitions/history',
        );
      }
      expect(result['tool_call_id'], 'call_1');
      expect(result['content'], 'subject: hi');
      // The canonical in-memory objects are untouched by serialization.
      expect(call.name, 'outlook.read_current_item');
    });

    test('UT-HIST-1b: with requiresToolResultName the result name serializes '
        'to the alias too', () async {
      final body = await capturedBody(
        Context(
          messages: [
            AssistantMessage(
              content: const [
                ToolCall(
                  id: 'call_1',
                  name: 'outlook.read_current_item',
                  arguments: {},
                ),
              ],
              api: 'openai-completions',
              provider: 'openai',
              model: 'gpt-4o-mini',
              usage: Usage.zero,
              stopReason: StopReason.toolUse,
              timestamp: DateTime.utc(2026),
            ),
            ToolResultMessage(
              toolCallId: 'call_1',
              toolName: 'outlook.read_current_item',
              content: const [TextContent(text: 'subject: hi')],
              isError: false,
              timestamp: DateTime.utc(2026),
            ),
          ],
        ),
        model: testModelWithResultNames,
      );
      final result = messagesOf(body)[1] as Map<String, dynamic>;
      expect(result['name'], 'fah1_outlook_dread_ucurrent_uitem');
    });

    test('collision fails BEFORE HTTP with both canonical names', () async {
      var calls = 0;
      final client = http_testing.MockClient.streaming((
        request,
        requestBody,
      ) async {
        calls++;
        return http.StreamedResponse(Stream.value(utf8.encode(okSse)), 200);
      });
      final stream = streamOpenAICompletions(
        testModel,
        Context(
          messages: const [],
          tools: [
            const Tool(
              name: 'outlook.read_current_item',
              description: 'a',
              parameters: <String, dynamic>{'type': 'object'},
            ),
            // A safe canonical tool literally named like the generated
            // alias of its sibling (E1).
            const Tool(
              name: 'fah1_outlook_dread_ucurrent_uitem',
              description: 'b',
              parameters: <String, dynamic>{'type': 'object'},
            ),
          ],
        ),
        const OpenAICompletionsOptions(apiKey: '[REDACTED:Sensitive-Value]'),
        client,
      );
      final events = await stream.toList();
      expect(calls, 0, reason: 'a collided request must never reach HTTP');
      final error = events.whereType<ErrorEvent>().single;
      expect(error.error.errorMessage, contains('outlook.read_current_item'));
      expect(
        error.error.errorMessage,
        contains('fah1_outlook_dread_ucurrent_uitem'),
      );
    });

    test('IT-PROV-1: streamed alias deltas resolve to the canonical tool '
        'before agent-facing creation', () async {
      final body = sseBody([
        {
          'id': 'chatcmpl-x',
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'id': 'call_9',
                    'type': 'function',
                    'function': {
                      'name': 'fah1_outlook_dread_ucurrent_uitem',
                      'arguments': '',
                    },
                  },
                ],
              },
            },
          ],
        },
        {
          'id': 'chatcmpl-x',
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'function': {'arguments': '{"maxChars":50}'},
                  },
                ],
              },
            },
          ],
        },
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
        Context(
          messages: const [],
          tools: const [
            Tool(
              name: 'outlook.read_current_item',
              description: 'a',
              parameters: <String, dynamic>{'type': 'object'},
            ),
          ],
        ),
        const OpenAICompletionsOptions(apiKey: '[REDACTED:Sensitive-Value]'),
        sseClient(body),
      );
      final message = await stream.result;
      final call = message.content.whereType<ToolCall>().single;
      // The agent-facing ToolCall carries the CANONICAL id — the alias
      // never leaks into dispatch, history or approvals.
      expect(call.name, 'outlook.read_current_item');
      expect(call.arguments, {'maxChars': 50});
      expect(call.id, 'call_9');
    });

    test('E3: a re-sent alias frame merges into the SAME block (no duplicate '
        'dispatch, no double decode)', () async {
      final body = sseBody([
        {
          'id': 'chatcmpl-r',
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'id': 'call_1',
                    'type': 'function',
                    'function': {
                      'name': 'fah1_outlook_dread_ucurrent_uitem',
                      'arguments': '{"maxChars":',
                    },
                  },
                ],
              },
            },
          ],
        },
        // A stuttering relay re-sends the frame: fresh id, SAME alias,
        // overlapping args (gh-1655 shape) — matching happens in
        // canonical space after decode.
        {
          'id': 'chatcmpl-r',
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'id': 'call_1b',
                    'type': 'function',
                    'function': {
                      'name': 'fah1_outlook_dread_ucurrent_uitem',
                      'arguments': '{"maxChars":50}',
                    },
                  },
                ],
              },
            },
          ],
        },
        {
          'id': 'chatcmpl-r',
          'choices': [
            {'delta': {}, 'finish_reason': 'tool_calls'},
          ],
        },
        'data: [DONE]\n\n',
      ]);
      final stream = streamOpenAICompletions(
        testModel,
        Context(
          messages: const [],
          tools: const [
            Tool(
              name: 'outlook.read_current_item',
              description: 'a',
              parameters: <String, dynamic>{'type': 'object'},
            ),
          ],
        ),
        const OpenAICompletionsOptions(apiKey: '[REDACTED:Sensitive-Value]'),
        sseClient(body),
      );
      final message = await stream.result;
      final calls = message.content.whereType<ToolCall>().toList();
      expect(calls, hasLength(1), reason: 'the resend must merge, not fork');
      expect(calls.single.name, 'outlook.read_current_item');
      expect(calls.single.arguments, {'maxChars': 50});
    });

    test(
      'unknown/history-only aliases stay unmapped (unknown-tool path)',
      () async {
        final body = sseBody([
          {
            'id': 'chatcmpl-y',
            'choices': [
              {
                'delta': {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call_1',
                      'type': 'function',
                      'function': {
                        'name': 'fah1_outlook_dread_ucurrent_uitem',
                        'arguments': '{}',
                      },
                    },
                  ],
                },
              },
            ],
          },
          {
            'id': 'chatcmpl-y',
            'choices': [
              {'delta': {}, 'finish_reason': 'tool_calls'},
            ],
          },
          'data: [DONE]\n\n',
        ]);
        // No outlook tool active: the alias must NOT resolve (never
        // decode-then-register) and surfaces verbatim as unknown.
        final stream = streamOpenAICompletions(
          testModel,
          simpleContext(),
          const OpenAICompletionsOptions(apiKey: '[REDACTED:Sensitive-Value]'),
          sseClient(body),
        );
        final message = await stream.result;
        final call = message.content.whereType<ToolCall>().single;
        expect(call.name, 'fah1_outlook_dread_ucurrent_uitem');
      },
    );
  });
}
