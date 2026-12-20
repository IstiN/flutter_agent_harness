import 'package:fa/services/agent_service.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/webllm/webllm_types.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('LastConnectionStore persistence', () {
    test('missing file loads as empty', () async {
      final env = MemoryExecutionEnv();
      final store = await LastConnectionStore.load(env);
      expect(store.connection, isNull);
    });

    test('corrupt file loads as empty instead of crashing', () async {
      final env = MemoryExecutionEnv();
      await env.writeFile('${env.cwd}/last_connection.json', 'not json {');
      final store = await LastConnectionStore.load(env);
      expect(store.connection, isNull);
    });

    test('wrong schema version loads as empty', () async {
      final env = MemoryExecutionEnv();
      await env.writeFile(
        '${env.cwd}/last_connection.json',
        '{"version": 99, "connection": {}}',
      );
      final store = await LastConnectionStore.load(env);
      expect(store.connection, isNull);
    });

    test('a malformed connection record loads as empty', () async {
      final env = MemoryExecutionEnv();
      await env.writeFile(
        '${env.cwd}/last_connection.json',
        '{"version": 1, "connection": "webllm"}',
      );
      final store = await LastConnectionStore.load(env);
      expect(store.connection, isNull);
    });

    test(
      'a hosted connection round-trips through the env filesystem',
      () async {
        final env = MemoryExecutionEnv();
        final store = await LastConnectionStore.load(env);
        await store.saveFromConfig(
          AgentConfig(
            providerKind: 'openai-completions',
            modelId: 'gpt-oss:120b',
            baseUrl: 'https://ollama.com/v1',
            apiKey: 'sk-secret',
          ),
        );

        final reloaded = await LastConnectionStore.load(env);
        final connection = reloaded.connection;
        expect(connection, isNotNull);
        expect(connection!.providerKind, 'openai-completions');
        expect(connection.modelId, 'gpt-oss:120b');
        expect(connection.baseUrl, 'https://ollama.com/v1');
        expect(connection.webllmPresetId, isNull);
        expect(connection.transformersJsPresetId, isNull);
      },
    );

    test('on-device connections round-trip with their preset ids', () async {
      final env = MemoryExecutionEnv();
      final store = await LastConnectionStore.load(env);
      await store.saveFromConfig(
        AgentConfig(
          providerKind: webLlmProviderKind,
          modelId: 'SmolLM2-1.7B-Instruct-q4f16_1-MLC',
          baseUrl: '',
          apiKey: '',
          contextWindow: 2048,
          maxTokens: 1024,
        ),
      );
      await store.saveFromConfig(
        AgentConfig(
          providerKind: transformersJsProviderKind,
          modelId: 'onnx-community/gemma-4-E2B-it-ONNX',
          baseUrl: '',
          apiKey: '',
          contextWindow: 4096,
          maxTokens: 1024,
        ),
      );

      // The last save wins.
      final reloaded = await LastConnectionStore.load(env);
      final connection = reloaded.connection!;
      expect(connection.providerKind, transformersJsProviderKind);
      expect(connection.modelId, 'onnx-community/gemma-4-E2B-it-ONNX');
      expect(
        connection.transformersJsPresetId,
        'onnx-community/gemma-4-E2B-it-ONNX',
      );
      expect(connection.baseUrl, isNull);
      expect(connection.webllmPresetId, isNull);

      // The earlier kinds map onto their own preset fields.
      expect(
        LastConnection.fromConfig(
          AgentConfig(
            providerKind: webLlmProviderKind,
            modelId: 'm',
            baseUrl: '',
            apiKey: '',
          ),
        ).webllmPresetId,
        'm',
      );
    });

    test('the store file lives at the sandbox root', () async {
      final env = MemoryExecutionEnv();
      final store = await LastConnectionStore.load(env);
      await store.save(
        const LastConnection(providerKind: 'openai-completions', modelId: 'm'),
      );

      final text = (await env.readTextFile(
        '${env.cwd}/${LastConnectionStore.fileName}',
      )).valueOrNull;
      expect(text, isNotNull);
      expect(text, contains('"openai-completions"'));
    });

    test('API keys are never persisted', () async {
      final env = MemoryExecutionEnv();
      final store = await LastConnectionStore.load(env);
      await store.saveFromConfig(
        AgentConfig(
          providerKind: 'openai-completions',
          modelId: 'openai/gpt-4o-mini',
          baseUrl: 'https://openrouter.ai/api/v1',
          apiKey: 'sk-secret-key',
        ),
      );

      final raw = (await env.readTextFile(
        '${env.cwd}/${LastConnectionStore.fileName}',
      )).valueOrNull!;
      expect(raw, isNot(contains('sk-secret-key')));
      expect(raw, isNot(contains('apiKey')));
      // The record itself carries no key field either.
      expect(
        LastConnection.fromJson(store.connection!.toJson()).modelId,
        'openai/gpt-4o-mini',
      );
    });

    test('the in-memory store keeps the record but writes nothing', () async {
      final store = LastConnectionStore.inMemory();
      await store.save(
        const LastConnection(providerKind: webLlmProviderKind, modelId: 'm'),
      );
      expect(store.connection?.modelId, 'm');
    });

    test(
      'a persisted gemma connection resets silently on load (gh-2004)',
      () async {
        final env = MemoryExecutionEnv();
        // A pre-removal record: the user last connected via the on-device
        // gemma provider (gh-2004 dropped that stack entirely).
        await env.writeFile(
          '${env.cwd}/${LastConnectionStore.fileName}',
          '{"version": 1, "connection": {"providerKind": "gemma", '
              '"modelId": "gemma-4-E2B-it", "gemmaPresetId": "gemma-4-E2B-it"}}',
        );

        final store = await LastConnectionStore.load(env);

        // Silent reset to the default (no last connection): the setup form
        // shows its cloud default instead, no crash, no migration.
        expect(store.connection, isNull);
        // The stale record does not linger: the store file is reset too, so
        // a later save starts clean.
        final text = (await env.readTextFile(
          '${env.cwd}/${LastConnectionStore.fileName}',
        )).valueOrNull;
        expect(text, isNull);
      },
    );

    test('saving over a reset store writes a fresh record', () async {
      final env = MemoryExecutionEnv();
      await env.writeFile(
        '${env.cwd}/${LastConnectionStore.fileName}',
        '{"version": 1, "connection": {"providerKind": "gemma", '
            '"modelId": "gemma-4-E2B-it", "gemmaPresetId": "gemma-4-E2B-it"}}',
      );
      final store = await LastConnectionStore.load(env);
      expect(store.connection, isNull);

      await store.save(
        const LastConnection(
          providerKind: 'openai-completions',
          modelId: 'gpt-4o-mini',
          baseUrl: 'https://openrouter.ai/api/v1',
        ),
      );

      final reloaded = await LastConnectionStore.load(env);
      expect(reloaded.connection?.providerKind, 'openai-completions');
    });

    test('thinkingLevel round-trips through the last connection', () async {
      final env = MemoryExecutionEnv();
      final store = await LastConnectionStore.load(env);
      await store.saveFromConfig(
        AgentConfig(
          providerKind: 'openai-completions',
          modelId: 'reasoning-model',
          baseUrl: 'https://example.com/v1',
          apiKey: '',
          thinkingLevel: 'medium',
        ),
      );
      final connection = (await LastConnectionStore.load(env)).connection!;
      expect(connection.thinkingLevel, 'medium');
    });
  });
}
