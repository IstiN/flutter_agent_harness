import 'dart:convert';
import 'dart:typed_data';

import 'package:fa_llm/fa_llm.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  final config = OpenRouterAudioConfig(apiKey: 'test-key');

  test('STT adapter forwards language/model/prompt and returns text', () async {
    late String body;
    final client = MockClient((request) async {
      body = request.body;
      return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {'content': 'hello'},
            },
          ],
        }),
        200,
      );
    });
    final adapter = OpenRouterVoiceSttAdapter(
      config,
      client: client,
      model: 'stt-model',
      prompt: 'P',
    );
    final text = await adapter.transcribe(
      Uint8List.fromList([1, 2]),
      language: 'ru',
      filename: 'u.wav',
    );
    expect(text, 'hello');
    final decoded = jsonDecode(body) as Map<String, dynamic>;
    expect(decoded['model'], 'stt-model');
  });

  test('TTS adapter yields audio deltas only', () async {
    final sse = StringBuffer()
      ..writeln(
        'data: ${jsonEncode({
          'choices': [
            {
              'delta': {
                'audio': {
                  'data': base64Encode([1, 2]),
                },
              },
            },
          ],
        })}',
      )
      ..writeln(
        'data: ${jsonEncode({
          'choices': [
            {
              'delta': {'content': 'x'},
            },
          ],
        })}',
      )
      ..writeln('data: [DONE]')
      ..writeln();
    final client = MockClient(
      (request) async => http.Response(sse.toString(), 200),
    );
    final adapter = OpenRouterVoiceTtsAdapter(
      config,
      client: client,
      model: 'tts-model',
      format: 'pcm16',
    );
    final chunks = await adapter.synthesize('hello', voice: 'alloy').toList();
    expect(chunks, [
      Uint8List.fromList([1, 2]),
    ]);
  });
}
