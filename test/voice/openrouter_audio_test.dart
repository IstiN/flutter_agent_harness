import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  final config = OpenRouterAudioConfig(
    apiKey: 'test-key',
    baseUrl: 'https://openrouter.test/api/v1///',
    referer: 'https://example.test',
    appTitle: 'test-app',
  );

  group('OpenRouterAudioConfig', () {
    test('normalises base URL and exposes headers', () {
      expect(config.baseUrl, 'https://openrouter.test/api/v1');
      expect(
        config.chatCompletionsUri.toString(),
        'https://openrouter.test/api/v1/chat/completions',
      );
      expect(config.headers['Content-Type'], 'application/json');
      expect(config.headers['Authorization'], 'Bearer test-key');
      expect(config.headers['HTTP-Referer'], 'https://example.test');
      expect(config.headers['X-Title'], 'test-app');
      expect(config.sttModel, contains('gemini'));
      expect(config.ttsModel, contains('audio'));
      expect(config.voice, 'alloy');
    });
  });

  group('OpenRouterSttClient', () {
    test('sends input_audio and parses string or list content', () async {
      final requests = <http.Request>[];
      final client = MockClient((request) async {
        requests.add(request);
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {'content': '  hello  '},
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final stt = OpenRouterSttClient(config, client: client);
      final text = await stt.transcribe(
        Uint8List.fromList([1, 2, 3]),
        model: 'stt/custom',
        language: 'ru',
        prompt: 'custom prompt',
      );
      expect(text, 'hello');
      expect(requests.single.headers['Authorization'], 'Bearer test-key');
      final body = jsonDecode(requests.single.body) as Map<String, Object?>;
      expect(body['model'], 'stt/custom');
      final messages = body['messages'] as List;
      final content = ((messages.first as Map)['content'] as List);
      expect((content[0] as Map)['text'], 'custom prompt');
      expect(
        ((content[1] as Map)['input_audio'] as Map)['data'],
        base64Encode([1, 2, 3]),
      );
      expect(((content[1] as Map)['input_audio'] as Map)['format'], 'wav');
    });

    test('uses default prompt and parses list content', () async {
      late Map<String, Object?> sent;
      final client = MockClient((request) async {
        sent = jsonDecode((request).body) as Map<String, Object?>;
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': [
                    {'text': 'part1 '},
                    {'text': 'part2'},
                    {'other': 1},
                    'ignored',
                  ],
                },
              },
            ],
          }),
          200,
        );
      });
      final stt = OpenRouterSttClient(config, client: client);
      expect(await stt.transcribe(Uint8List(0)), 'part1 part2');
      final msg = (sent['messages'] as List).first as Map;
      final text = ((msg['content'] as List).first as Map)['text'];
      expect(text, 'Transcribe the speech verbatim. Output only text.');
    });

    test('language hint in default instruction', () async {
      late String instruction;
      final client = MockClient((request) async {
        final body = jsonDecode((request).body) as Map<String, Object?>;
        final messages = body['messages'] as List;
        instruction =
            (((messages.first as Map)['content'] as List).first as Map)['text']
                as String;
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {'content': 'ok'},
              },
            ],
          }),
          200,
        );
      });
      await OpenRouterSttClient(
        config,
        client: client,
      ).transcribe(Uint8List(0), language: 'de');
      expect(instruction, contains('de speech'));
    });

    test('surfaces HTTP, JSON and shape errors', () async {
      Future<void> expectError(http.Response response, Matcher matcher) async {
        final stt = OpenRouterSttClient(
          config,
          client: MockClient((_) async => response),
        );
        await expectLater(stt.transcribe(Uint8List(0)), throwsA(matcher));
      }

      await expectError(
        http.Response('bad gateway', 502),
        isA<OpenRouterAudioException>(),
      );
      await expectError(
        http.Response('{oops', 200),
        isA<OpenRouterAudioException>(),
      );
      await expectError(
        http.Response('[]', 200),
        isA<OpenRouterAudioException>(),
      );
      await expectError(
        http.Response('{"choices":[]}', 200),
        isA<OpenRouterAudioException>(),
      );
      await expectError(
        http.Response('{"choices":[{}]}', 200),
        isA<OpenRouterAudioException>(),
      );
      await expectError(
        http.Response('{"choices":[{"message":{"content":7}}]}', 200),
        isA<OpenRouterAudioException>(),
      );
    });

    test('exception string includes status', () {
      const e = OpenRouterAudioException('nope', statusCode: 429);
      expect(e.toString(), contains('429'));
      expect(e.toString(), contains('nope'));
    });
  });

  group('OpenRouterTtsClient', () {
    test('sends audio modalities and decodes SSE text/audio deltas', () async {
      late http.Request request;
      final body = StringBuffer()
        ..writeln('data: {"choices":[{"delta":{"content":"Hel"}}]}')
        ..writeln()
        ..writeln(': comment')
        ..writeln('event: ping')
        ..writeln('data: {"choices":[{"delta":{"audio":{"data":"AQI="}}}]}')
        ..writeln('data: {"choices":[{"delta":{"audio":"AwQ="}}]}')
        ..writeln('data: {"choices":[{"delta":{"foo":"bar"}}]}')
        ..writeln('data: {"choices":[{"delta":{"content":""}}]}')
        ..writeln('data: {"choices":[]}')
        ..writeln('data: {"choices":[{"delta":{"content":"lo"}}]}')
        ..writeln('data: {"choices":[]}')
        ..writeln('data: {"choices":[{"delta":{"audio":{"data":""}}}]}');
      final client = MockClient((r) async {
        request = r;
        return http.Response(body.toString(), 200);
      });
      final tts = OpenRouterTtsClient(config, client: client);
      final events = await tts
          .synthesize(
            'hello',
            model: 'tts/custom',
            voice: 'nova',
            format: 'pcm16',
          )
          .toList();
      expect(events[0].text, 'Hel');
      expect(events[1].audio, [1, 2]);
      expect(events[2].audio, [3, 4]);
      expect(events[3].text, 'lo');
      final sent = jsonDecode(request.body) as Map<String, Object?>;
      expect(sent['model'], 'tts/custom');
      expect(sent['modalities'], ['text', 'audio']);
      expect((sent['audio'] as Map)['voice'], 'nova');
      expect((sent['audio'] as Map)['format'], 'pcm16');
      expect(sent['stream'], true);
      final message = (sent['messages'] as List).first as Map;
      expect(message['content'], 'hello');
    });

    test('combines multiple text choices and stops at done', () async {
      final client = MockClient(
        (_) async => http.Response(
          'data: {"choices":[{"delta":{"content":"a"}},{"delta":{"content":"b"}}]}\n'
          'data: [DONE]\n'
          'data: {"choices":[{"delta":{"content":"ignored"}}]}\n',
          200,
        ),
      );
      final events = await OpenRouterTtsClient(
        config,
        client: client,
      ).synthesize('x').toList();
      expect(events.single.text, 'ab');
    });

    test('surfaces HTTP, SSE JSON and base64 errors', () async {
      Future<void> expectError(String body, Matcher matcher) async {
        final tts = OpenRouterTtsClient(
          config,
          client: MockClient((_) async => http.Response(body, 200)),
        );
        await expectLater(tts.synthesize('x').toList(), throwsA(matcher));
      }

      final badStatus = OpenRouterTtsClient(
        config,
        client: MockClient((_) async => http.Response('denied', 401)),
      );
      await expectLater(
        badStatus.synthesize('x').toList(),
        throwsA(isA<OpenRouterAudioException>()),
      );
      await expectError('data: {oops\n', isA<OpenRouterAudioException>());
      await expectError('data: []\n', isA<OpenRouterAudioException>());
      await expectError(
        'data: {"choices":[{"delta":{"audio":{"data":"!!!"}}}]}\n',
        isA<OpenRouterAudioException>(),
      );
    });

    test('ignores malformed choices and sparse deltas', () async {
      final client = MockClient(
        (_) async => http.Response(
          'data: {"choices":"not-a-list"}\n'
          'data: {"choices":[1,{"delta":"x"},{"delta":{"content":"ok"}}]}\n'
          'data: {"choices":[{"delta":{"audio":{"data":"AQI="}}}]}\n',
          200,
        ),
      );
      final events = await OpenRouterTtsClient(
        config,
        client: client,
      ).synthesize('x').toList();
      expect(events[0].text, 'ok');
      expect(events[1].audio, [1, 2]);
    });

    test('breaking out of the stream stops further deltas', () async {
      final client = MockClient(
        (_) async => http.Response(
          'data: {"choices":[{"delta":{"content":"first"}}]}\n'
          'data: {"choices":[{"delta":{"content":"second"}}]}\n',
          200,
        ),
      );
      final seen = <OpenRouterAudioDelta>[];
      await for (final event in OpenRouterTtsClient(
        config,
        client: client,
      ).synthesize('x')) {
        seen.add(event);
        break;
      }
      expect(seen.single.text, 'first');
    });
  });
}
