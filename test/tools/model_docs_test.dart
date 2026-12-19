// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cli/agent_cli_tools.dart'
    show resolveModelDocsTarget;
import 'package:flutter_agent_harness/src/model_roles/media_model_slots.dart';
import 'package:flutter_agent_harness/src/model_roles/models_config.dart';
import 'package:test/test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('mediaModelDocsUrls', () {
    test('builds AIN proxy candidates and strips /v1', () {
      final urls = mediaModelDocsUrls(
        'https://api.aiin.by/v1/',
        '/bytedance/seedance-2.0-mini/',
      );
      final strings = urls.map((u) => u.toString()).toList();
      expect(
        strings.first,
        'https://api.aiin.by/models/bytedance/seedance-2.0-mini/llms.txt',
      );
      expect(
        strings,
        contains(
          'https://api.aiin.by/v1/models/bytedance/seedance-2.0-mini/llms.txt',
        ),
      );
    });

    test('prefers OpenRouter site-root path for OR hosts', () {
      final urls = mediaModelDocsUrls('https://openrouter.ai/api/v1', 'x/y');
      expect(urls.first.toString(), 'https://openrouter.ai/x/y/llms.txt');
    });

    test('empty model yields no candidates', () {
      expect(mediaModelDocsUrls('https://api.aiin.by', '  '), isEmpty);
    });
  });

  group('ModelDocsFetcher', () {
    test('falls back across candidates and caches the hit', () async {
      final seen = <String>[];
      final client = MockClient((request) async {
        seen.add(request.url.toString());
        expect(request.headers.values, contains('Bearer sk-test'));
        if (request.url.path.contains('/v1/models/')) {
          return http.Response(
            '# AIIN API - Seedance\n| `duration` | `integer` | ... |',
            200,
            headers: const {'content-type': 'text/plain; charset=utf-8'},
          );
        }
        return http.Response('not found', 404);
      });
      final cache = ModelDocsCache(
        ttl: const Duration(minutes: 5),
        now: () => DateTime.utc(2026),
      );
      final fetcher = ModelDocsFetcher(client: client, cache: cache);
      const target = ModelDocsTarget(
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'bytedance/seedance-2.0-mini',
        apiKey: 'sk-test',
      );
      final first = await fetcher.fetch(target);
      expect(first, isNotNull);
      expect(
        first!.url.path,
        '/v1/models/bytedance/seedance-2.0-mini/llms.txt',
      );
      expect(first.text, contains('duration'));
      final calls = seen.length;
      final second = await fetcher.fetch(target);
      expect(second!.text, first.text);
      expect(seen.length, calls, reason: 'second fetch must hit the cache');
      cache.clear();
      await fetcher.fetch(target);
      expect(seen.length, greaterThan(calls));
    });

    test('returns null when every candidate fails', () async {
      final client = MockClient((_) async => http.Response('nope', 404));
      final fetcher = ModelDocsFetcher(client: client);
      expect(
        await fetcher.fetch(
          const ModelDocsTarget(baseUrl: 'https://api.aiin.by', modelId: 'x/y'),
        ),
        isNull,
      );
    });

    test('cached entry expires after ttl', () {
      var now = DateTime.utc(2026);
      final cache = ModelDocsCache(
        ttl: const Duration(minutes: 5),
        now: () => now,
      );
      cache.put(
        'k',
        ModelDocsResult(text: 'doc', url: Uri.parse('https://x/doc')),
      );
      expect(cache.peek('k')?.text, 'doc');
      now = now.add(const Duration(minutes: 6));
      expect(cache.peek('k'), isNull);
    });
  });

  group('modelDocsTool', () {
    AgentTool toolFor(
      ModelDocsTarget? Function(ModelDocsCategory, String?) resolve,
      MockClient client,
    ) => modelDocsTool(
      resolve: (category, override) async => resolve(category, override),
      httpClient: client,
    );

    test('returns llms.txt text for resolved model', () async {
      final client = MockClient(
        (request) async => http.Response('# docs ${request.url}', 200),
      );
      final tool = toolFor(
        (category, override) => ModelDocsTarget(
          baseUrl: 'https://api.aiin.by/v1',
          modelId: override ?? 'aiin/aiin_video',
        ),
        client,
      );
      final result = await tool.execute(
        {'category': 'video', 'model': 'bytedance/seedance-2.0-mini'},
        null,
        null,
      );
      expect(result.content.single, isA<TextContent>());
      expect(
        (result.content.single as TextContent).text,
        contains(
          'https://api.aiin.by/models/bytedance/seedance-2.0-mini/llms.txt',
        ),
      );
    });

    test('explains unconfigured slot and missing docs', () async {
      final client = MockClient((_) async => http.Response('', 404));
      final noSlot = toolFor((_, _) => null, client);
      final noSlotResult = await noSlot.execute({}, null, null);
      expect(
        (noSlotResult.content.single as TextContent).text,
        contains('No endpoint configured'),
      );

      final unsupported = toolFor(
        (category, override) => ModelDocsTarget(
          baseUrl: 'https://api.aiin.by',
          modelId: override ?? 'x/y',
        ),
        client,
      );
      final result = await unsupported.execute(
        {'category': 'image', 'model': 'unknown/model'},
        null,
        null,
      );
      final text = (result.content.single as TextContent).text;
      expect(text, contains('No llms.txt documentation found'));
      expect(text, contains('unknown/model'));
    });

    test('category parses with video default', () {
      expect(ModelDocsCategory.parse(null), ModelDocsCategory.video);
      expect(ModelDocsCategory.parse('speech'), ModelDocsCategory.speech);
      expect(ModelDocsCategory.parse('weird'), ModelDocsCategory.video);
    });
  });

  group('resolveModelDocsTarget', () {
    Future<ModelDocsTarget?> resolve(
      ModelDocsCategory category, {
      ModelsConfig? config,
      String? override,
      Future<String?> Function(String)? resolveKey,
    }) => resolveModelDocsTarget(
      modelsConfig: config,
      category: category,
      override: override,
      mainBaseUrl: 'https://api.minimax.io/v1',
      mainModelId: 'main-model',
      mainApiKey: 'main-key',
      resolveKey: resolveKey ?? (_) async => 'slot-key',
    );

    test('speech and music categories have no llms.txt target', () async {
      expect(await resolve(ModelDocsCategory.speech), isNull);
      expect(await resolve(ModelDocsCategory.music), isNull);
    });

    test('empty slot config and missing slot return null', () async {
      expect(
        await resolve(ModelDocsCategory.video, config: ModelsConfig()),
        isNull,
      );
      expect(
        await resolve(ModelDocsCategory.image, config: ModelsConfig()),
        isNull,
      );
    });

    test(
      'video target uses slot endpoint and per-call model override',
      () async {
        final config = ModelsConfig(
          slots: {
            'videoGeneration': const MediaSlotModelConfig(
              providerKind: 'openai-completions',
              baseUrl: 'https://api.minimax.io/v1',
              modelId: 'MiniMax-H3',
            ),
          },
        );
        final plain = await resolve(ModelDocsCategory.video, config: config);
        expect(plain!.baseUrl, 'https://api.minimax.io/v1');
        expect(plain.modelId, 'MiniMax-H3');
        expect(plain.apiKey, 'main-key');
        final overridden = await resolve(
          ModelDocsCategory.video,
          config: config,
          override: '  custom-video ',
        );
        expect(overridden!.modelId, 'custom-video');
      },
    );

    test(
      'image target resolves the imageGeneration slot and override',
      () async {
        final config = ModelsConfig(
          slots: {
            'imageGeneration': const MediaSlotModelConfig(
              providerKind: 'openai-completions',
              baseUrl: 'https://api.minimax.io/v1',
              modelId: 'image-1',
            ),
          },
        );
        final target = await resolve(ModelDocsCategory.image, config: config);
        expect(target!.baseUrl, 'https://api.minimax.io/v1');
        expect(target.modelId, 'image-1');
        final overridden = await resolve(
          ModelDocsCategory.image,
          config: config,
          override: 'image-2',
        );
        expect(overridden!.modelId, 'image-2');
      },
    );
  });

  group('resolveHostModelDocsTarget', () {
    test('resolves video/image slots and rejects speech/music', () async {
      final media = MediaToolServices(
        modelsConfig: ModelsConfig(
          slots: {
            'videoGeneration': const MediaSlotModelConfig(
              providerKind: 'openai-completions',
              baseUrl: 'https://api.minimax.io/v1',
              modelId: 'MiniMax-H3',
            ),
            'imageGeneration': const MediaSlotModelConfig(
              providerKind: 'openai-completions',
              baseUrl: 'https://api.minimax.io/v1',
              modelId: 'image-1',
            ),
          },
        ),
        resolveKey: (name) async => 'slot-key',
        mainApiKey: () => 'main-key',
      );
      final video = await resolveHostModelDocsTarget(
        media: media,
        category: ModelDocsCategory.video,
        override: null,
        mainBaseUrl: 'https://api.minimax.io/v1',
        mainModelId: 'main',
      );
      expect(video!.modelId, 'MiniMax-H3');
      final image = await resolveHostModelDocsTarget(
        media: media,
        category: ModelDocsCategory.image,
        override: 'fresh-image',
        mainBaseUrl: 'https://api.minimax.io/v1',
        mainModelId: 'main',
      );
      expect(image!.modelId, 'fresh-image');
      expect(
        await resolveHostModelDocsTarget(
          media: media,
          category: ModelDocsCategory.speech,
          override: null,
          mainBaseUrl: 'https://api.minimax.io/v1',
          mainModelId: 'main',
        ),
        isNull,
      );
      final empty = MediaToolServices(
        modelsConfig: ModelsConfig(),
        mainApiKey: () => 'main-key',
      );
      expect(
        await resolveHostModelDocsTarget(
          media: empty,
          category: ModelDocsCategory.video,
          override: null,
          mainBaseUrl: 'https://api.minimax.io/v1',
          mainModelId: 'main',
        ),
        isNull,
      );
      expect(
        await resolveHostModelDocsTarget(
          media: empty,
          category: ModelDocsCategory.image,
          override: null,
          mainBaseUrl: 'https://api.minimax.io/v1',
          mainModelId: 'main',
        ),
        isNull,
      );
    });
  });
}
