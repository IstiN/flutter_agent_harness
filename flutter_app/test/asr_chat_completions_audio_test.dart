import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/asr_service.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

void main() {
  test('composer transcriber uses chat completions webm input_audio', () async {
    late http.BaseRequest seen;
    var bodyText = '';
    final client = http_testing.MockClient.streaming((request, body) async {
      seen = request;
      bodyText = await body.bytesToString();
      return http.StreamedResponse(
        Stream.value(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'content': [
                      {'type': 'text', 'text': 'draft '},
                      {'type': 'output_text', 'text': 'transcript'},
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
    final bytes = Uint8List.fromList(const [4, 3, 2, 1]);
    final transcriber = WhisperTranscriber(
      config: TranscribeAudioConfig(
        modelId: 'aiin/aiin_transcribe',
        apiKey: 'sk-aiin-test',
        baseUrl: 'https://api.aiin.by/v1',
        wire: TranscriptionWire.chatCompletionsAudio,
      ),
      httpClient: client,
    );

    final text = await transcriber.transcribe(
      bytes: bytes,
      filename: 'microphone-1.webm',
    );

    expect(text, 'draft transcript');
    expect(seen.url.toString(), 'https://api.aiin.by/v1/chat/completions');
    expect(seen.headers['authorization'], 'Bearer sk-aiin-test');
    final body = jsonDecode(bodyText) as Map<String, dynamic>;
    expect(body['model'], 'aiin/aiin_transcribe');
    expect(body['stream'], isFalse);
    final messages = body['messages'] as List;
    final parts = (messages.single as Map)['content'] as List;
    expect(parts.single, {
      'type': 'input_audio',
      'input_audio': {'data': base64Encode(bytes), 'format': 'webm'},
    });
  });

  test('preferBatch skips the realtime stream for a streaming alias', () async {
    late http.BaseRequest seen;
    var bodyText = '';
    var wsCalled = false;
    final client = http_testing.MockClient.streaming((request, body) async {
      seen = request;
      bodyText = await body.bytesToString();
      return http.StreamedResponse(
        Stream.value(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': 'status'},
                },
              ],
            }),
          ),
        ),
        200,
      );
    });
    final transcriber = WhisperTranscriber(
      config: TranscribeAudioConfig(
        modelId: 'ain/ain_transcribe_stream',
        apiKey: 'test-key',
        baseUrl: 'https://api.aiin.by/v1',
        wire: TranscriptionWire.chatCompletionsAudio,
      ),
      httpClient: client,
      ainWsConnector: (uri, {headers}) async {
        wsCalled = true;
        throw StateError('must not open realtime stream');
      },
      streaming: true,
    );
    final text = await transcriber.transcribe(
      bytes: Uint8List.fromList(const [4, 3, 2, 1]),
      filename: 'microphone-1.wav',
      preferBatch: true,
    );
    expect(text, 'status');
    expect(wsCalled, isFalse);
    expect(seen.url.toString(), 'https://api.aiin.by/v1/chat/completions');
    final body = jsonDecode(bodyText) as Map<String, dynamic>;
    expect(body['model'], 'aiin/aiin_transcribe');
  });
}
