// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Request/message shaping for the OpenAI Completions adapter, split out of
// openai_completions_test.dart for the gh-1232 whole-tree loc ceiling
// (gh-2653 rework): serialization round-trips, message conversion, and the
// text-only image-content rejection. Streaming behavior and finish_reason
// classification stay in openai_completions_test.dart.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

import 'openai_completions_fixtures.dart';

void main() {
  group('serialization round-trip', () {
    test('context types survive JSON round-trip', () {
      final timestamp = DateTime.fromMillisecondsSinceEpoch(1767225600000);
      final context = Context(
        systemPrompt: 'sys',
        messages: [
          UserMessage.text('plain text', timestamp: timestamp),
          UserMessage(
            content: const [
              TextContent(text: 'with image'),
              ImageContent(data: 'aGk=', mimeType: 'image/png'),
            ],
            timestamp: timestamp,
          ),
          AssistantMessage(
            content: const [
              TextContent(text: 'answer', textSignature: 'sig'),
              ThinkingContent(
                thinking: 'hmm',
                thinkingSignature: 'rs_1',
                redacted: true,
              ),
              ToolCall(
                id: 'call_1',
                name: 'tool',
                arguments: {'a': 1},
                thoughtSignature: 'ts',
              ),
            ],
            api: 'openai-completions',
            provider: 'openai',
            model: 'gpt-4o-mini',
            responseModel: 'gpt-4o-mini-2024',
            responseId: 'chatcmpl-1',
            usage: const Usage(
              input: 1,
              output: 2,
              cacheRead: 3,
              cacheWrite: 4,
              cacheWrite1h: 1,
              reasoning: 1,
              totalTokens: 10,
              cost: UsageCost(
                input: 0.1,
                output: 0.2,
                cacheRead: 0.3,
                cacheWrite: 0.4,
                total: 1.0,
              ),
            ),
            stopReason: StopReason.toolUse,
            errorMessage: 'oops',
            timestamp: timestamp,
          ),
          ToolResultMessage(
            toolCallId: 'call_1',
            toolName: 'tool',
            content: const [
              TextContent(text: 'result'),
              ImageContent(data: 'aGk=', mimeType: 'image/png'),
            ],
            isError: true,
            timestamp: timestamp,
          ),
        ],
        tools: const [
          Tool(
            name: 'tool',
            description: 'desc',
            parameters: {'type': 'object'},
          ),
        ],
      );

      final roundTripped = Context.fromJson(
        jsonDecode(jsonEncode(context.toJson())) as Map<String, dynamic>,
      );
      expect(jsonEncode(roundTripped.toJson()), jsonEncode(context.toJson()));
    });
  });

  group('message conversion', () {
    /// Streams [context] through a capturing client and returns the decoded
    /// request body.
    Future<Map<String, dynamic>> sentBody(Model model, Context context) async {
      Map<String, dynamic>? body;
      final client = http_testing.MockClient.streaming((
        request,
        requestBody,
      ) async {
        body = jsonDecode(
          await requestBody.bytesToString(),
        ) as Map<String, dynamic>;
        return http.StreamedResponse(Stream.value(utf8.encode(okSse)), 200);
      });
      final stream = streamOpenAICompletions(
        model,
        context,
        const OpenAICompletionsOptions(apiKey: 'test-key'),
        client,
      );
      await stream.result;
      return body!;
    }

    List<dynamic> messagesOf(Map<String, dynamic> body) =>
        body['messages'] as List<dynamic>;

    test('pipe-separated tool call ids reduce to the call id part', () async {
      final body = await sentBody(
        testModel,
        Context(
          messages: [
            AssistantMessage(
              content: const [
                ToolCall(id: 'call_abc|rest', name: 'read', arguments: {}),
              ],
              api: 'openai-completions',
              provider: 'openai',
              model: 'gpt-4o-mini',
              usage: Usage.zero,
              stopReason: StopReason.toolUse,
              timestamp: DateTime.utc(2026),
            ),
            ToolResultMessage(
              toolCallId: 'call_abc|rest',
              toolName: 'read',
              content: const [TextContent(text: 'done')],
              isError: false,
              timestamp: DateTime.utc(2026),
            ),
          ],
        ),
      );
      final messages = messagesOf(body);
      final toolCalls =
          (messages[0] as Map<String, dynamic>)['tool_calls'] as List<dynamic>;
      expect((toolCalls.single as Map<String, dynamic>)['id'], 'call_abc');
      expect((messages[1] as Map<String, dynamic>)['tool_call_id'], 'call_abc');
    });

    test('LiteLLM __thought__ ids survive the 40-char truncation', () async {
      // LiteLLM front-ends (e.g. CodeMie) embed Gemini thought signatures in
      // the tool call id; truncating to 40 chars cuts the signature and
      // Vertex rejects the replay with a thought_signature base64 400.
      const id =
          'call_1__thought__AY89a1/iNNoNrbr00Ol855b2afwvdIggWYS82e7HyYKw/'
          'NAl9qdHlXg22FbsngPcjZ4seDHxawOwWiN+1YqczTxWpFtyn8j1X4Hji5Y9';
      final body = await sentBody(
        testModel,
        Context(
          messages: [
            AssistantMessage(
              content: const [ToolCall(id: id, name: 'read', arguments: {})],
              api: 'openai-completions',
              provider: 'openai',
              model: 'gpt-4o-mini',
              usage: Usage.zero,
              stopReason: StopReason.toolUse,
              timestamp: DateTime.utc(2026),
            ),
            ToolResultMessage(
              toolCallId: id,
              toolName: 'read',
              content: const [TextContent(text: 'done')],
              isError: false,
              timestamp: DateTime.utc(2026),
            ),
          ],
        ),
      );
      final messages = messagesOf(body);
      final toolCalls =
          (messages[0] as Map<String, dynamic>)['tool_calls'] as List<dynamic>;
      expect((toolCalls.single as Map<String, dynamic>)['id'], id);
      expect((messages[1] as Map<String, dynamic>)['tool_call_id'], id);
    });

    test(
      'thinking and tool call blocks are skipped in user messages',
      () async {
        final body = await sentBody(
          testModel,
          Context(
            messages: [
              UserMessage(
                content: const [
                  TextContent(text: 'hi'),
                  ThinkingContent(thinking: 'not valid here'),
                  ToolCall(id: 'c1', name: 'read', arguments: {}),
                ],
                timestamp: DateTime.utc(2026),
              ),
            ],
          ),
        );
        expect(messagesOf(body), [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'hi'},
            ],
          },
        ]);
      },
    );

    test('assistant thinking is sent under the signature key', () async {
      final body = await sentBody(
        testModel,
        Context(
          messages: [
            AssistantMessage(
              content: const [
                TextContent(text: 'answer'),
                ThinkingContent(
                  thinking: 'hmm',
                  thinkingSignature: 'reasoning_content',
                ),
              ],
              api: 'openai-completions',
              provider: 'openai',
              model: 'gpt-4o-mini',
              usage: Usage.zero,
              stopReason: StopReason.stop,
              timestamp: DateTime.utc(2026),
            ),
          ],
        ),
      );
      final assistant = messagesOf(body).single as Map<String, dynamic>;
      expect(assistant['content'], 'answer');
      expect(assistant['reasoning_content'], 'hmm');
    });

    test('decodable thought signatures add reasoning_details', () async {
      final body = await sentBody(
        testModel,
        Context(
          messages: [
            AssistantMessage(
              content: const [
                ToolCall(
                  id: 'c1',
                  name: 'read',
                  arguments: {},
                  thoughtSignature: '{"type":"reasoning.text"}',
                ),
              ],
              api: 'openai-completions',
              provider: 'openai',
              model: 'gpt-4o-mini',
              usage: Usage.zero,
              stopReason: StopReason.toolUse,
              timestamp: DateTime.utc(2026),
            ),
          ],
        ),
      );
      final assistant = messagesOf(body).single as Map<String, dynamic>;
      expect(assistant['reasoning_details'], [
        {'type': 'reasoning.text'},
      ]);
    });

    test(
      'an assistant message with neither content nor tool calls is skipped',
      () async {
        final body = await sentBody(
          testModel,
          Context(
            messages: [
              UserMessage.text('hi', timestamp: DateTime.utc(2026)),
              AssistantMessage(
                content: const [ThinkingContent(thinking: 'unsigned')],
                api: 'openai-completions',
                provider: 'openai',
                model: 'gpt-4o-mini',
                usage: Usage.zero,
                stopReason: StopReason.stop,
                timestamp: DateTime.utc(2026),
              ),
            ],
          ),
        );
        expect(messagesOf(body), [
          {'role': 'user', 'content': 'hi'},
        ]);
      },
    );

    test(
      'an image-only tool result attaches the image for vision models',
      () async {
        final body = await sentBody(
          testModel,
          Context(
            messages: [
              ToolResultMessage(
                toolCallId: 'c1',
                toolName: 'read',
                content: const [
                  ImageContent(data: 'aGk=', mimeType: 'image/png'),
                ],
                isError: false,
                timestamp: DateTime.utc(2026),
              ),
            ],
          ),
        );
        final messages = messagesOf(body);
        expect(
          (messages[0] as Map<String, dynamic>)['content'],
          '(see attached image)',
        );
        final followUp = messages[1] as Map<String, dynamic>;
        expect(followUp['role'], 'user');
        expect(followUp['content'], [
          {'type': 'text', 'text': 'Attached image(s) from tool result:'},
          {
            'type': 'image_url',
            'image_url': {'url': 'data:image/png;base64,aGk='},
          },
        ]);
      },
    );

    test('compat requiresToolResultName adds the tool name', () async {
      final namedModel = Model(
        id: 'gpt-4o-mini',
        api: 'openai-completions',
        provider: 'openai',
        baseUrl: 'https://api.openai.com/v1',
        contextWindow: 128000,
        maxTokens: 16384,
        compat: const OpenAICompletionsCompat(requiresToolResultName: true),
      );
      final body = await sentBody(
        namedModel,
        Context(
          messages: [
            ToolResultMessage(
              toolCallId: 'c1',
              toolName: 'read',
              content: const [TextContent(text: 'done')],
              isError: false,
              timestamp: DateTime.utc(2026),
            ),
          ],
        ),
      );
      final tool = messagesOf(body).single as Map<String, dynamic>;
      expect(tool['name'], 'read');
    });

    test('google endpoint skips the OpenAI-only strict field', () async {
      final googleModel = Model(
        id: 'gemini-2.0-flash',
        api: 'openai-completions',
        provider: 'google',
        baseUrl: 'https://generativelanguage.googleapis.com/v1',
        contextWindow: 1000000,
        maxTokens: 8192,
      );
      final body = await sentBody(
        googleModel,
        Context(
          messages: [
            UserMessage(content: 'hello', timestamp: DateTime.utc(2026)),
          ],
          tools: [
            Tool(
              name: 'get_weather',
              description: 'Get the weather',
              parameters: {
                'type': 'object',
                'properties': {
                  'location': {'type': 'string'},
                },
              },
            ),
          ],
        ),
      );
      final tools = body['tools'] as List;
      expect(tools, hasLength(1));
      final tool = tools.single as Map<String, dynamic>;
      expect(
        tool.containsKey('strict'),
        isFalse,
        reason: 'Gemini rejects the OpenAI-only strict field with 400',
      );
    });
  });

  group('text-only endpoint rejects image content (issue #42)', () {
    // The verbatim z.ai glm-5.3 rejection: image/mixed history replayed to
    // a text-only chat endpoint.
    const content400 =
        '{"error":{"code":"1211","message":"'
        "messages.content.type is invalid, allowed values: ['text']\"}}";

    Context imageContext() => Context(
      messages: [
        UserMessage(
          content: const [
            TextContent(text: 'what is on this image?'),
            ImageContent(data: 'aGk=', mimeType: 'image/png'),
          ],
          timestamp: DateTime.utc(2026),
        ),
      ],
    );

    test('retries once with images downgraded to placeholders', () async {
      final bodies = <String>[];
      var calls = 0;
      final client = http_testing.MockClient.streaming((request, body) async {
        calls++;
        bodies.add(await body.bytesToString());
        if (calls == 1) {
          return http.StreamedResponse(
            Stream.value(utf8.encode(content400)),
            400,
          );
        }
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              sseBody([
                {
                  'choices': [
                    {
                      'delta': {'content': 'no image seen'},
                    },
                  ],
                },
                {
                  'choices': [
                    {'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
                  ],
                },
                'data: [DONE]\n\n',
              ]),
            ),
          ),
          200,
          headers: {'content-type': 'text/event-stream'},
        );
      });

      final stream = streamOpenAICompletions(
        testModel,
        imageContext(),
        const OpenAICompletionsOptions(apiKey: 'test-key'),
        client,
      );

      final events = await stream.toList();
      expect(events.whereType<ErrorEvent>(), isEmpty);
      final done = events.last as DoneEvent;
      expect(done.reason, StopReason.stop);
      expect(
        done.message.content.whereType<TextContent>().map((b) => b.text).join(),
        contains('no image seen'),
      );

      expect(calls, 2);
      // First attempt carried the image part; the retry must not.
      expect(bodies[0], contains('image_url'));
      expect(bodies[1], isNot(contains('image_url')));
      expect(bodies[1], contains('image omitted'));
    });

    test('an unrelated 400 does not retry', () async {
      var calls = 0;
      final client = http_testing.MockClient.streaming((request, body) async {
        calls++;
        return http.StreamedResponse(
          Stream.value(utf8.encode('{"error":{"message":"bad request"}}')),
          400,
        );
      });

      final stream = streamOpenAICompletions(
        testModel,
        imageContext(),
        const OpenAICompletionsOptions(apiKey: 'test-key'),
        client,
      );

      final events = await stream.toList();
      expect(calls, 1);
      expect(events.whereType<ErrorEvent>(), isNotEmpty);
    });

    test(
      'an image-content 400 without images in the request does not retry',
      () async {
        var calls = 0;
        final client = http_testing.MockClient.streaming((request, body) async {
          calls++;
          return http.StreamedResponse(
            Stream.value(utf8.encode(content400)),
            400,
          );
        });

        final stream = streamOpenAICompletions(
          testModel,
          simpleContext(),
          const OpenAICompletionsOptions(apiKey: 'test-key'),
          client,
        );

        final events = await stream.toList();
        expect(calls, 1);
        expect(events.whereType<ErrorEvent>(), isNotEmpty);
      },
    );
  });
}
