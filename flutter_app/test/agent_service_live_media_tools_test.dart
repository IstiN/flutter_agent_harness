import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/media_tools.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:image/image.dart' as image;

const _origin = 'https://api.aiin.example/v1';
final _hostKeyName = ProviderRegistry.keyNameFor(_origin);

Future<void> _waitFor(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('condition did not become true');
}

String _toolText(ToolExecutionResult result) =>
    result.content.whereType<TextContent>().map((b) => b.text).join('\n');

http.Client _visionClient(List<String?> authorizations) =>
    http_testing.MockClient.streaming((request, body) async {
      expect(request.url.toString(), '$_origin/chat/completions');
      authorizations.add(request.headers['authorization']);
      final payload = jsonEncode({
        'id': 'chatcmpl-test',
        'object': 'chat.completion.chunk',
        'created': 1234567890,
        'model': 'aiin/aiin_flash',
        'choices': [
          {
            'index': 0,
            'delta': {'role': 'assistant', 'content': 'A tiny red pixel.'},
            'finish_reason': null,
          },
        ],
      });
      final done = jsonEncode({
        'id': 'chatcmpl-test',
        'object': 'chat.completion.chunk',
        'created': 1234567890,
        'model': 'aiin/aiin_flash',
        'choices': [
          {'index': 0, 'delta': {}, 'finish_reason': 'stop'},
        ],
      });
      return http.StreamedResponse(
        Stream.fromIterable([
          'data: $payload\n\n',
          'data: $done\n\n',
        ]).transform(utf8.encoder),
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    });

AgentConfig _config() => AgentConfig(
  providerKind: 'openai-completions',
  modelId: 'text-only-main',
  baseUrl: _origin,
  apiKey: 'main-connection-key',
);

void main() {
  test(
    'inspect_image and read auto-inspection execute through the live AIN slot',
    () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final png = image.Image(width: 2, height: 2)..getPixel(0, 0).r = 255;
      await env.writeBinaryFile(
        '/work/shot.png',
        Uint8List.fromList(image.encodePng(png)),
      );
      final registry = ProviderRegistry.inMemory();
      await registry.upsert(
        const CustomProvider(
          id: 'host',
          name: 'AIN',
          baseUrl: _origin,
          modelId: 'aiin/aiin_flash',
          provenance: 'host',
          kind: 'host-session',
        ),
      );
      registry.rememberSessionKey('host', 'bridged-one');
      final store = MediaModelsStore.inMemory();
      final authorizations = <String?>[];
      final gateway = MediaGateway(
        env: env,
        store: store,
        fallback: () => MediaFallback(
          providerKind: _config().providerKind,
          baseUrl: _config().baseUrl,
          modelId: _config().modelId,
          apiKey: _config().apiKey,
        ),
        resolveKey: (name) async => registry.keyValueForName(name),
        httpClient: _visionClient(authorizations),
      );
      final service = await AgentService.create(
        config: _config(),
        env: env,
        providerRegistry: registry,
        mediaModelsStore: store,
        mediaGatewayOverride: gateway,
        watchExternalSessions: false,
        parseExecutor: null,
      );
      addTearDown(service.dispose);

      AgentTool? inspect() => service.agent.state.tools
          .whereType<AgentTool>()
          .where((tool) => tool.name == 'inspect_image')
          .firstOrNull;

      await _waitFor(() => service.toolAvailability['inspect_image'] != null);
      expect(inspect(), isNull);
      expect(
        service.toolAvailability['inspect_image']!.capabilityPresent,
        isFalse,
      );

      await store.setOverride(
        MediaSlot.vision,
        MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: _origin,
          modelId: 'aiin/aiin_flash',
          apiKeyName: _hostKeyName,
          providerId: 'host',
        ),
      );
      await _waitFor(() => inspect() != null);
      final registered = inspect()!;
      expect(
        service.toolAvailability['inspect_image']!.capabilityPresent,
        isTrue,
      );
      expect(service.toolAvailability['inspect_image']!.enabled, isTrue);

      Future<ToolExecutionResult> callInspect() => service.agent.toolExecutor(
        const ToolCall(
          id: 'inspect-1',
          name: 'inspect_image',
          arguments: {'path': '/work/shot.png'},
        ),
        null,
        null,
      );

      final first = await callInspect();
      expect(_toolText(first), contains('A tiny red pixel.'));
      expect(authorizations, ['Bearer bridged-one']);

      // The SAME registered tool resolves the current bridged key on its next
      // call. Neither schema nor description captures either credential.
      registry.rememberSessionKey('host', 'bridged-two');
      final second = await callInspect();
      expect(_toolText(second), contains('A tiny red pixel.'));
      expect(authorizations, ['Bearer bridged-one', 'Bearer bridged-two']);
      expect(identical(inspect(), registered), isTrue);
      final publicShape =
          '${registered.description} ${jsonEncode(registered.parameters)}';
      expect(publicShape, isNot(contains('bridged-one')));
      expect(publicShape, isNot(contains('bridged-two')));

      // The core read tool receives the same live resolver: reading an image
      // performs a real auto-inspection request, not a filename-only fallback.
      final read = await service.agent.toolExecutor(
        const ToolCall(
          id: 'read-1',
          name: 'read',
          arguments: {'path': '/work/shot.png'},
        ),
        null,
        null,
      );
      expect(_toolText(read), contains('A tiny red pixel.'));
      expect(authorizations.last, 'Bearer bridged-two');

      await store.setOverride(
        MediaSlot.vision,
        const MediaSlotOverride(
          providerKind: 'chatgpt-codex',
          baseUrl: _origin,
          modelId: 'aiin/aiin_flash',
          keyless: true,
        ),
      );
      await _waitFor(() => inspect() == null);
      expect(
        service.toolAvailability['inspect_image']!.capabilityPresent,
        isFalse,
      );

      // An explicit unsupported opt-out and a missing credential are likewise
      // unavailable; neither can resurrect the stale adopted tool on reapply.
      await store.setOverride(
        MediaSlot.vision,
        const MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: _origin,
          modelId: 'aiin/aiin_flash',
          unsupported: true,
          keyless: true,
        ),
      );
      await store.setOverride(
        MediaSlot.vision,
        MediaSlotOverride(
          providerKind: 'openai-completions',
          baseUrl: _origin,
          modelId: 'aiin/aiin_flash',
          apiKeyName: _hostKeyName,
        ),
      );
      registry.rememberSessionKey('host', '');
      await _waitFor(
        () => !service.toolAvailability['inspect_image']!.capabilityPresent,
      );
      service.setToolEnabled('inspect_image', true);
      await Future<void>.delayed(Duration.zero);
      expect(inspect(), isNull);
    },
  );
}
