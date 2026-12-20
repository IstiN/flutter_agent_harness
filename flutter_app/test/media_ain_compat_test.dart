import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/media_tools.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const fallback = MediaFallback(
    providerKind: 'openai-completions',
    baseUrl: 'https://api.aiin.by/v1',
    modelId: 'aiin/aiin_flash',
    apiKey: '',
  );

  test(
    'generateImage accepts AIIN images[] and downloads /v1/media with auth',
    () async {
      final env = MemoryExecutionEnv();
      final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 1, 2, 3]);
      String? mediaAuth;
      Map<String, dynamic>? imageBody;
      final client = http_testing.MockClient((request) async {
        if (request.url.path == '/v1/images/generations') {
          imageBody = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'images': [
                {'url': '/v1/media/abc'},
              ],
              'count': 1,
            }),
            200,
          );
        }
        if (request.url.path == '/v1/media/abc') {
          mediaAuth = request.headers['authorization'];
          return http.Response.bytes(png, 200);
        }
        return http.Response('not found', 404);
      });
      final store = MediaModelsStore.inMemory();
      await store.setOverride(
        MediaSlot.imageGeneration,
        const MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'aiin/aiin_image',
          apiKeyName: 'MEDIA_KEY',
        ),
      );
      final gateway = MediaGateway(
        env: env,
        fallback: () => fallback,
        store: store,
        resolveKey: (name) async => name == 'MEDIA_KEY' ? 'k' : null,
        httpClient: client,
      );
      final image = await gateway.generateImage(
        prompt: 'red car',
        size: '1792x1024',
      );
      expect(imageBody!['model'], 'aiin/aiin_image');
      expect(imageBody!['size'], '1792x1024');
      expect(image.path, endsWith('.png'));
      expect(image.bytes, png);
      expect(mediaAuth, 'Bearer k');
    },
  );

  test(
    'generateVideo follows AIN OpenAI-compatible /v1/videos paths',
    () async {
      final env = MemoryExecutionEnv();
      final mp4 = Uint8List.fromList([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70]);
      final paths = <String>[];
      String? contentAuth;
      final client = http_testing.MockClient((request) async {
        paths.add('${request.method} ${request.url.path}');
        if (request.method == 'POST' && request.url.path == '/v1/videos') {
          return http.Response(
            jsonEncode({'id': 'job1', 'job_id': 'job1', 'status': 'pending'}),
            200,
          );
        }
        if (request.method == 'GET' && request.url.path == '/v1/videos/job1') {
          return http.Response(
            jsonEncode({
              'job_id': 'job1',
              'status': 'completed',
              'video_url': '/v1/video/generations/job1/content',
            }),
            200,
          );
        }
        if (request.method == 'GET' &&
            request.url.path == '/v1/videos/job1/content') {
          contentAuth = request.headers['authorization'];
          return http.Response.bytes(mp4, 200);
        }
        return http.Response('not found', 404);
      });
      final store = MediaModelsStore.inMemory();
      await store.setOverride(
        MediaSlot.videoGeneration,
        const MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: 'https://api.aiin.by/v1',
          modelId: 'aiin/aiin_video',
          apiKeyName: 'VIDEO_KEY',
        ),
      );
      final gateway = MediaGateway(
        env: env,
        fallback: () => fallback,
        store: store,
        resolveKey: (name) async => name == 'VIDEO_KEY' ? 'vk' : null,
        httpClient: client,
        videoPollInterval: const Duration(milliseconds: 1),
      );
      final video = await gateway.generateVideo(
        prompt: 'a cat',
        seconds: 5,
        size: '1280x720',
      );
      expect(paths, [
        'POST /v1/videos',
        'GET /v1/videos/job1',
        'GET /v1/videos/job1/content',
      ]);
      expect(video.path, endsWith('.mp4'));
      expect(video.bytes, mp4);
      expect(contentAuth, 'Bearer vk');
    },
  );
}
