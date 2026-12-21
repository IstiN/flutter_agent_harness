import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/media_tools.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

final class _PcmStreamingClient extends http.BaseClient {
  _PcmStreamingClient(this.chunks);

  final List<Uint8List> chunks;
  final requests = <http.Request>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request is http.Request) requests.add(request);
    return http.StreamedResponse(
      Stream<Uint8List>.fromIterable(chunks),
      200,
      headers: {'content-type': 'audio/pcm;rate=24000;channels=1'},
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'speakCached stores under generated/tts and reuses identical text',
    () async {
      final env = MemoryExecutionEnv();
      var requests = 0;
      final client = http_testing.MockClient((request) async {
        requests++;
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
        env: env,
        fallback: () => const MediaFallback(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.test/v1',
          modelId: 'gpt-5',
          apiKey: '',
        ),
        store: store,
        httpClient: client,
      );

      final first = await gateway.speakCached(text: 'Привет, мир');
      expect(first.path, startsWith('generated/tts/'));
      expect(first.path, endsWith('.mp3'));
      expect(first.bytes, hasLength(64));
      expect(requests, 1);
      expect((await env.readBinaryFile(first.path)).valueOrNull, hasLength(64));

      final second = await gateway.speakCached(text: 'Привет, мир');
      expect(second.path, first.path);
      expect(second.bytes, hasLength(64));
      expect(requests, 1, reason: 'repeated text must not re-call TTS');

      final other = await gateway.speakCached(text: 'Другой текст');
      expect(other.path, isNot(first.path));
      expect(requests, 2);
    },
  );

  test('managed aiin speech alias omits voice/format and sniffs wav', () async {
    final env = MemoryExecutionEnv();
    var requests = 0;
    Map<String, dynamic>? body;
    final wav = Uint8List.fromList([
      0x52,
      0x49,
      0x46,
      0x46,
      0x00,
      0x00,
      0x00,
      0x00,
      0x57,
      0x41,
      0x56,
      0x45,
      0x66,
      0x6d,
      0x74,
      0x20,
    ]);
    final client = http_testing.MockClient((request) async {
      requests++;
      body = jsonDecode(request.body) as Map<String, dynamic>;
      return http.Response.bytes(wav, 200);
    });
    final store = MediaModelsStore.inMemory();
    await store.setOverride(
      MediaSlot.audioTts,
      const MediaSlotOverride(
        providerKind: 'openai-completions',
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'aiin/aiin_speech',
        keyless: true,
      ),
    );
    final gateway = MediaGateway(
      env: env,
      fallback: () => const MediaFallback(
        providerKind: 'openai-completions',
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'gpt-5',
        apiKey: '',
      ),
      store: store,
      httpClient: client,
    );

    final first = await gateway.speakCached(text: 'Привет');
    expect(body!.containsKey('voice'), isFalse);
    expect(body!.containsKey('response_format'), isFalse);
    expect(first.path, endsWith('.wav'));
    expect(first.bytes, wav);
    expect(requests, 1);

    final second = await gateway.speakCached(text: 'Привет');
    expect(second.path, first.path);
    expect(requests, 1);
  });

  test('managed raw audio/pcm response is wrapped into playable wav', () async {
    final env = MemoryExecutionEnv();
    final pcm = Uint8List.fromList(List.filled(200, 0));
    final client = http_testing.MockClient(
      (request) async =>
          http.Response.bytes(pcm, 200, headers: {'content-type': 'audio/pcm'}),
    );
    final store = MediaModelsStore.inMemory();
    await store.setOverride(
      MediaSlot.audioTts,
      const MediaSlotOverride(
        providerKind: 'openai-completions',
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'aiin/aiin_speech',
        keyless: true,
      ),
    );
    final gateway = MediaGateway(
      env: env,
      fallback: () => const MediaFallback(
        providerKind: 'openai-completions',
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'gpt-5',
        apiKey: '',
      ),
      store: store,
      httpClient: client,
    );
    final file = await gateway.speakCached(text: 'Привет');
    expect(file.path, endsWith('.wav'));
    expect(file.bytes.sublist(0, 4), [0x52, 0x49, 0x46, 0x46]);
    expect(file.bytes.length, greaterThan(pcm.length));
  });
  test(
    'managed aiin speech alias streams wav without response_format',
    () async {
      final env = MemoryExecutionEnv();
      final wav = Uint8List.fromList([
        0x52,
        0x49,
        0x46,
        0x46,
        0x00,
        0x00,
        0x00,
        0x00,
        0x57,
        0x41,
        0x56,
        0x45,
        0x66,
        0x6d,
        0x74,
        0x20,
      ]);
      final client = http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body.containsKey('response_format'), isFalse);
        expect(body.containsKey('voice'), isFalse);
        return http.Response.bytes(wav, 200);
      });
      final store = MediaModelsStore.inMemory();
      await store.setOverride(
        MediaSlot.audioTts,
        const MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'ain/ain_speech',
          keyless: true,
        ),
      );
      final gateway = MediaGateway(
        env: env,
        fallback: () => const MediaFallback(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'gpt-5',
          apiKey: '',
        ),
        store: store,
        httpClient: client,
      );

      final chunks = await gateway.speakStream(text: 'Привет').toList();
      expect(chunks, hasLength(1));
      expect(chunks.single, wav);
    },
  );

  test(
    'managed alias retries without a stale voice on 400 invalid argument',
    () async {
      final env = MemoryExecutionEnv();
      final wav = Uint8List.fromList([
        0x52,
        0x49,
        0x46,
        0x46,
        0x00,
        0x00,
        0x00,
        0x00,
        0x57,
        0x41,
        0x56,
        0x45,
        0x66,
        0x6d,
        0x74,
        0x20,
      ]);
      final bodies = <Map<String, dynamic>>[];
      final client = http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        bodies.add(body);
        if ((body['voice'] ?? '') == 'sarah') {
          return http.Response(
            '{"error":{"message":"HTTP 400: Request contains an invalid '
            'argument.","code":400}}',
            400,
          );
        }
        return http.Response.bytes(wav, 200);
      });
      final store = MediaModelsStore.inMemory();
      await store.setOverride(
        MediaSlot.audioTts,
        const MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'ain_speech',
          voice: 'sarah',
          keyless: true,
        ),
      );
      final gateway = MediaGateway(
        env: env,
        fallback: () => const MediaFallback(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'gpt-5',
          apiKey: '',
        ),
        store: store,
        httpClient: client,
      );

      final chunks = await gateway.speakStream(text: 'Привет').toList();
      expect(chunks, hasLength(1));
      expect(chunks.single, wav);
      expect(bodies, hasLength(2));
      expect(bodies.first['voice'], 'sarah');
      expect(bodies.last.containsKey('voice'), isFalse);
      expect(bodies.last.containsKey('response_format'), isFalse);
    },
  );

  test(
    'openai TTS retries wav when the provider rejects mp3 response_format',
    () async {
      final env = MemoryExecutionEnv();
      final formats = <String>[];
      final wav = Uint8List.fromList([
        0x52,
        0x49,
        0x46,
        0x46,
        0x00,
        0x00,
        0x00,
        0x00,
        0x57,
        0x41,
        0x56,
        0x45,
        0x66,
        0x6d,
        0x74,
        0x20,
      ]);
      final client = http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final format = body['response_format'] as String;
        formats.add(format);
        if (format != 'wav') {
          return http.Response(
            '{"error":{"message":"response_format \"$format\" is not '
            'supported by this provider. Supported: pcm, wav."}}',
            400,
          );
        }
        return http.Response.bytes(wav, 200);
      });
      final store = MediaModelsStore.inMemory();
      await store.setOverride(
        MediaSlot.audioTts,
        const MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.test/v1',
          modelId: 'some-tts-model',
          voice: 'sarah',
          keyless: true,
        ),
      );
      final gateway = MediaGateway(
        env: env,
        fallback: () => const MediaFallback(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.test/v1',
          modelId: 'gpt-5',
          apiKey: '',
        ),
        store: store,
        httpClient: client,
      );

      final file = await gateway.speakCached(text: 'Привет');
      expect(formats, ['mp3', 'wav']);
      expect(file.path, endsWith('.wav'));
      expect(file.bytes, wav);
    },
  );

  test(
    'speakStream accumulates PCM into one gapless wav and caches it',
    () async {
      final env = MemoryExecutionEnv();
      final client = _PcmStreamingClient([
        Uint8List.fromList(List.filled(20000, 1)),
        Uint8List.fromList(List.filled(20000, 2)),
        Uint8List.fromList(List.filled(20000, 3)),
      ]);
      final store = MediaModelsStore.inMemory();
      await store.setOverride(
        MediaSlot.audioTts,
        const MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.test/v1',
          modelId: 'elevenlabs/eleven-flash-v2.5',
          voice: 'sarah',
          keyless: true,
        ),
      );
      final gateway = MediaGateway(
        env: env,
        fallback: () => const MediaFallback(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.test/v1',
          modelId: 'gpt-5',
          apiKey: '',
        ),
        store: store,
        httpClient: client,
      );

      final chunks = await gateway.speakStream(text: 'Привет').toList();
      expect(chunks, hasLength(1));
      expect(chunks.single.sublist(0, 4), 'RIFF'.codeUnits);
      expect(chunks.single.length, 60000 + 44);
      final body =
          jsonDecode(client.requests.single.body) as Map<String, dynamic>;
      expect(body['model'], 'elevenlabs/eleven-flash-v2.5');
      expect(body['voice'], 'sarah');
      expect(body['response_format'], 'pcm');

      final fromCache = await gateway.speakStream(text: 'Привет').toList();
      expect(fromCache, hasLength(1));
      expect(client.requests, hasLength(1));
      expect(fromCache.single.length, 60000 + 44);
    },
  );
}
