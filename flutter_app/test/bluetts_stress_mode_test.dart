import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/aiin_voice_stream.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/media_tools.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

final class _FakeWs implements AiinWsConnection {
  _FakeWs(this.onMessage);

  final void Function(_FakeWs ws, String message) onMessage;
  final controller = StreamController<dynamic>();
  final added = <String>[];

  @override
  Stream<dynamic> get stream => controller.stream;

  @override
  void add(String message) {
    added.add(message);
    onMessage(this, message);
  }

  void emit(Object frame) {
    if (!controller.isClosed) controller.add(frame);
  }

  @override
  Future<void> close() async {
    if (!controller.isClosed) await controller.close();
  }
}

/// AIIN-host TTS gateway with a non-`aiin_tts` model id, so the websocket
/// stream is not auto-selected and speech goes through the OpenAI-compatible
/// HTTP `/audio/speech` paths.
Future<MediaGateway> _aiinHttpGateway(http.Client client) async {
  final store = MediaModelsStore.inMemory();
  await store.setOverride(
    MediaSlot.audioTts,
    const MediaSlotOverride(
      providerKind: 'openai-completions',
      baseUrl: 'https://api.aiin.by/v1',
      modelId: 'tts-1',
      voice: 'jonathan',
      keyless: true,
    ),
  );
  return MediaGateway(
    env: MemoryExecutionEnv(),
    fallback: () => const MediaFallback(
      providerKind: 'openai-completions',
      baseUrl: 'https://api.test/v1',
      modelId: 'gpt-5',
      apiKey: '',
    ),
    store: store,
    httpClient: client,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('BlueTTS stress mode constant is mix', () {
    expect(aiinBlueTtsStressMode, 'mix');
  });

  test('AIIN TTS websocket session.update sends stress_mode=mix', () async {
    late _FakeWs socket;
    final connector = (Uri uri, {Map<String, String>? headers}) async {
      socket = _FakeWs((ws, message) {
        final json = jsonDecode(message) as Map<String, dynamic>;
        if (json['type'] == 'text.done') {
          ws.emit(Uint8List.fromList([1, 2, 3, 4]));
          ws.emit(jsonEncode({'type': 'audio.done'}));
        }
      });
      return socket;
    };
    final store = MediaModelsStore.inMemory();
    await store.setOverride(
      MediaSlot.audioTts,
      const MediaSlotOverride(
        providerKind: 'openai-completions',
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'aiin/aiin_tts',
        voice: 'jonathan',
        keyless: true,
      ),
    );
    final gateway = MediaGateway(
      env: MemoryExecutionEnv(),
      fallback: () => const MediaFallback(
        providerKind: 'openai-completions',
        baseUrl: 'https://api.test/v1',
        modelId: 'gpt-5',
        apiKey: '',
      ),
      store: store,
      ainWsConnector: connector,
    );
    await gateway.speak(text: 'Привет, я Дж+онатан');
    final session = jsonDecode(socket.added.first) as Map<String, dynamic>;
    expect(session['type'], 'session.update');
    expect(session['stress_mode'], 'mix');
    expect((session['session'] as Map)['stress_mode'], 'mix');
  });

  test('non-AIIN HTTP speech does not send stress_mode', () async {
    http.Request? seen;
    final client = http_testing.MockClient((request) async {
      seen = request;
      return http.Response.bytes(Uint8List.fromList(List.filled(64, 7)), 200);
    });
    final store = MediaModelsStore.inMemory();
    await store.setOverride(
      MediaSlot.audioTts,
      const MediaSlotOverride(
        providerKind: 'openai-completions',
        baseUrl: 'https://api.test/v1',
        modelId: 'tts-1',
        voice: 'alloy',
        keyless: true,
      ),
    );
    final gateway = MediaGateway(
      env: MemoryExecutionEnv(),
      fallback: () => const MediaFallback(
        providerKind: 'openai-completions',
        baseUrl: 'https://api.test/v1',
        modelId: 'gpt-5',
        apiKey: '',
      ),
      store: store,
      httpClient: client,
    );
    await gateway.speak(text: 'hello');
    final body = jsonDecode(seen!.body) as Map<String, dynamic>;
    expect(body.containsKey('stress_mode'), isFalse);
  });

  test('AIIN-host HTTP speech (_postSpeech) sends stress_mode=mix', () async {
    final bodies = <Map<String, dynamic>>[];
    final client = http_testing.MockClient((request) async {
      bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
      return http.Response.bytes(Uint8List.fromList(List.filled(64, 7)), 200);
    });
    final gateway = await _aiinHttpGateway(client);
    await gateway.speak(text: 'Привет');
    expect(bodies, isNotEmpty);
    expect(bodies.first['stress_mode'], 'mix');
    expect(bodies.first['input'], 'Привет');
  });

  test('AIIN-host HTTP speech stream sends stress_mode=mix', () async {
    final bodies = <Map<String, dynamic>>[];
    final client = http_testing.MockClient((request) async {
      bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
      return http.Response.bytes(Uint8List.fromList(List.filled(64, 7)), 200);
    });
    final gateway = await _aiinHttpGateway(client);
    final chunks = await gateway.speakStream(text: 'Пока').toList();
    expect(chunks, isNotEmpty);
    expect(bodies, isNotEmpty);
    expect(bodies.first['stress_mode'], 'mix');
    expect(bodies.first['response_format'], 'pcm');
  });
}
