import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

void main() {
  test('default remains legacy whisperMultipart', () {
    const config = TranscribeAudioConfig(apiKey: 'key');
    expect(config.wire, TranscriptionWire.whisperMultipart);
  });

  test('tool sends exact non-streaming webm input_audio request', () async {
    final env = MemoryExecutionEnv();
    final bytes = Uint8List.fromList(const [0, 1, 2, 253, 255]);
    await env.writeBinaryFile('take.webm', bytes);
    late http.BaseRequest seen;
    var seenBody = '';
    final client = http_testing.MockClient.streaming((request, body) async {
      seen = request;
      seenBody = await body.bytesToString();
      return http.StreamedResponse(
        Stream.value(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': ' transcript '},
                },
              ],
            }),
          ),
        ),
        200,
      );
    });
    final tool = transcribeAudioTool(
      env,
      TranscribeAudioConfig(
        modelId: 'aiin/aiin_transcribe',
        apiKey: 'sk-test',
        baseUrl: 'https://api.aiin.by/v1/',
        httpClient: client,
        wire: TranscriptionWire.chatCompletionsAudio,
      ),
    );

    final result = await tool.execute(const {'path': 'take.webm'}, null, null);

    expect(result.content.whereType<TextContent>().single.text, 'transcript');
    expect(seen.method, 'POST');
    expect(seen.url.toString(), 'https://api.aiin.by/v1/chat/completions');
    expect(seen.headers['authorization'], 'Bearer sk-test');
    expect(seen.headers['content-type'], 'application/json');
    expect(jsonDecode(seenBody), {
      'model': 'aiin/aiin_transcribe',
      'stream': false,
      'messages': [
        {
          'role': 'user',
          'content': [
            {
              'type': 'input_audio',
              'input_audio': {'data': base64Encode(bytes), 'format': 'webm'},
            },
          ],
        },
      ],
    });
  });

  test(
    'assistant text parts concatenate for composer and tool parser',
    () async {
      final client = http_testing.MockClient.streaming((request, body) async {
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'content': [
                        {'type': 'text', 'text': 'hello '},
                        {'type': 'output_text', 'text': 'world'},
                        {
                          'type': 'image_url',
                          'image_url': {'url': 'ignored'},
                        },
                      ],
                    },
                  },
                ],
              }),
            ),
          ),
          200,
        );
      });
      final text = await transcribeAudioWithConfig(
        TranscribeAudioConfig(
          apiKey: 'key',
          httpClient: client,
          wire: TranscriptionWire.chatCompletionsAudio,
        ),
        bytes: Uint8List.fromList(const [1, 2, 3]),
        filename: 'microphone.webm',
      );
      expect(text, 'hello world');
    },
  );

  test('webm format helper handles normal and unknown names', () {
    expect(transcribeAudioFormat('microphone.WEBM'), 'webm');
    expect(transcribeAudioFormat('take.m4a'), 'm4a');
    expect(transcribeAudioFormat('unknown'), 'webm');
  });
}
