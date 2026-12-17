import 'dart:convert';

import 'package:fa/boot/boot_config_codec.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/services/session_keys_store.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('restorableBootConfig', () {
    const connection = LastConnection(
      providerKind: 'openai-completions',
      modelId: 'k3-256k',
      baseUrl: 'https://api.kimi.com/coding/v1',
    );

    test('null when nothing was ever configured', () {
      expect(
        restorableBootConfig(
          connection: null,
          registry: null,
          sessionKeysStore: null,
        ),
        isNull,
      );
    });

    test('null when the connection has no endpoint yet', () {
      expect(
        restorableBootConfig(
          connection: const LastConnection(
            providerKind: 'openai-completions',
            modelId: 'k3-256k',
          ),
          registry: null,
          sessionKeysStore: null,
        ),
        isNull,
      );
    });

    test('null for on-device connections (the quick start re-offers them)', () {
      expect(
        restorableBootConfig(
          connection: const LastConnection(
            providerKind: 'webllm',
            modelId: 'preset-1',
          ),
          registry: null,
          sessionKeysStore: null,
        ),
        isNull,
      );
    });

    test('null when the hosted key is gone (setup shows prefilled)', () {
      expect(
        restorableBootConfig(
          connection: connection,
          registry: null,
          sessionKeysStore: SessionKeysStore.inMemory(),
        ),
        isNull,
      );
    });

    test('the hosted key resolves from the saved-keys store', () {
      final config = restorableBootConfig(
        connection: connection,
        registry: null,
        sessionKeysStore: SessionKeysStore.inMemory({
          'OPENROUTER_API_KEY': 'sk-saved',
        }),
      );
      expect(config, isNotNull);
      expect(config!.apiKey, 'sk-saved');
      expect(config.modelId, 'k3-256k');
      expect(config.baseUrl, 'https://api.kimi.com/coding/v1');
      expect(config.providerKind, 'openai-completions');
    });

    test('a matching custom provider supplies its registry key', () async {
      final registry = ProviderRegistry.inMemory();
      final provider = await registry.add(
        name: 'Kimi',
        baseUrl: connection.baseUrl!,
        modelId: 'k3-256k',
      );
      registry.rememberKey(provider.id, 'sk-custom');
      final config = restorableBootConfig(
        connection: connection,
        registry: registry,
        sessionKeysStore: SessionKeysStore.inMemory({
          'OPENROUTER_API_KEY': 'sk-saved',
        }),
      );
      expect(config!.apiKey, 'sk-custom');
    });

    test('a keyless custom endpoint restores without a key', () async {
      const local = LastConnection(
        providerKind: 'openai-completions',
        modelId: 'llama-3.2',
        baseUrl: 'http://localhost:11434/v1',
      );
      final registry = ProviderRegistry.inMemory();
      await registry.add(
        name: 'Local',
        baseUrl: local.baseUrl!,
        modelId: 'llama-3.2',
      );
      final config = restorableBootConfig(
        connection: local,
        registry: registry,
        sessionKeysStore: null,
      );
      expect(config, isNotNull);
      expect(config!.apiKey, isEmpty);
    });

    test('a model-less connection does not restore (issue #1020)', () async {
      // The z.ai report: a provider registered without a model persisted a
      // model-less last connection — restoring it boots an unusable chat,
      // so the boot falls back to the setup form instead. The key half is
      // satisfied (a remembered registry key) so ONLY the missing model
      // blocks the restore.
      const modelLess = LastConnection(
        providerKind: 'openai-completions',
        modelId: '',
        baseUrl: 'http://localhost:11434/v1',
      );
      final registry = ProviderRegistry.inMemory();
      final provider = await registry.add(
        name: 'Local',
        baseUrl: modelLess.baseUrl!,
        modelId: '',
      );
      registry.rememberKey(provider.id, 'sk-local');
      expect(
        restorableBootConfig(
          connection: modelLess,
          registry: registry,
          sessionKeysStore: null,
        ),
        isNull,
      );
    });

    test('a google (Gemini) connection restores with GOOGLE_API_KEY', () {
      final config = restorableBootConfig(
        connection: const LastConnection(
          providerKind: 'google',
          modelId: 'gemini-3-flash',
          baseUrl: 'https://generativelanguage.googleapis.com/v1beta',
        ),
        registry: null,
        sessionKeysStore: SessionKeysStore.inMemory({
          'GOOGLE_API_KEY': 'g-key',
        }),
      );
      expect(config, isNotNull);
      expect(config!.providerKind, 'google');
      expect(config.apiKey, 'g-key');
      expect(config.modelId, 'gemini-3-flash');
    });

    test(
      'a google connection restores through the custom provider key',
      () async {
        const conn = LastConnection(
          providerKind: 'google',
          modelId: 'gemini-3-flash',
          baseUrl: 'https://generativelanguage.googleapis.com/v1beta',
        );
        final registry = ProviderRegistry.inMemory();
        final provider = await registry.add(
          name: 'Gemini',
          baseUrl: conn.baseUrl!,
          modelId: 'gemini-3-flash',
        );
        registry.rememberKey(provider.id, 'g-custom');
        final config = restorableBootConfig(
          connection: conn,
          registry: registry,
          sessionKeysStore: SessionKeysStore.inMemory(),
        );
        expect(config, isNotNull);
        expect(config!.apiKey, 'g-custom');
      },
    );

    test('a copilot connection restores through its registry key', () async {
      const conn = LastConnection(
        providerKind: 'copilot',
        modelId: 'gpt-4.1',
        baseUrl: 'https://api.githubcopilot.com',
      );
      final registry = ProviderRegistry.inMemory();
      final provider = await registry.add(
        name: 'copilot-octocat',
        baseUrl: conn.baseUrl!,
        modelId: 'gpt-4.1',
      );
      registry.rememberKey(provider.id, 'gho_custom');
      final config = restorableBootConfig(
        connection: conn,
        registry: registry,
        sessionKeysStore: SessionKeysStore.inMemory(),
      );
      expect(config, isNotNull);
      expect(config!.providerKind, 'copilot');
      expect(config.apiKey, 'gho_custom');
    });

    test('a copilot connection restores through the entry-scoped '
        'FA_KEY_COPILOT name', () async {
      const conn = LastConnection(
        providerKind: 'copilot',
        modelId: 'gpt-4.1',
        baseUrl: 'https://api.githubcopilot.com',
      );
      final registry = ProviderRegistry.inMemory();
      await registry.add(
        name: 'copilot-octocat',
        baseUrl: conn.baseUrl!,
        modelId: 'gpt-4.1',
      );
      final config = restorableBootConfig(
        connection: conn,
        registry: registry,
        sessionKeysStore: SessionKeysStore.inMemory({
          'FA_KEY_COPILOT_COPILOT_OCTOCAT': 'gho_scoped',
        }),
      );
      expect(config, isNotNull);
      expect(config!.apiKey, 'gho_scoped');
    });

    test('null for a google connection whose key is gone', () {
      expect(
        restorableBootConfig(
          connection: const LastConnection(
            providerKind: 'google',
            modelId: 'gemini-3-flash',
            baseUrl: 'https://generativelanguage.googleapis.com/v1beta',
          ),
          registry: null,
          sessionKeysStore: SessionKeysStore.inMemory(),
        ),
        isNull,
      );
    });

    test('null when a keyed custom entry lost its key (issue #329)', () async {
      final env = MemoryExecutionEnv();
      await env.writeFile(
        '${env.cwd}/providers.json',
        jsonEncode({
          'version': 1,
          'providers': [
            {
              'id': 'p1',
              'name': 'z.ai',
              'baseUrl': 'https://api.z.ai/api/coding/paas/v4',
              'modelId': 'glm-4.7',
              'requiresKey': true,
            },
          ],
        }),
      );
      expect(
        restorableBootConfig(
          connection: const LastConnection(
            providerKind: 'openai-completions',
            modelId: 'glm-4.7',
            baseUrl: 'https://api.z.ai/api/coding/paas/v4',
          ),
          registry: await ProviderRegistry.load(env),
          sessionKeysStore: SessionKeysStore.inMemory(),
        ),
        isNull,
        reason: 'a doomed keyless auto-connect would 401 on the first turn',
      );
    });

    test(
      'a keyless custom endpoint still boots (Ollama stays legal)',
      () async {
        final registry = ProviderRegistry.inMemory();
        final ollama = await registry.add(
          name: 'Ollama',
          baseUrl: 'http://127.0.0.1:11434/v1',
          modelId: 'llama3',
        );
        expect(ollama.requiresKey, isFalse);
        final config = restorableBootConfig(
          connection: const LastConnection(
            providerKind: 'openai-completions',
            modelId: 'llama3',
            baseUrl: 'http://127.0.0.1:11434/v1',
          ),
          registry: registry,
          sessionKeysStore: SessionKeysStore.inMemory(),
        );
        expect(config, isNotNull);
        expect(config!.apiKey, '');
      },
    );

    test('the AIIN entry-scoped key survives a web restart', () async {
      final env = MemoryExecutionEnv();
      final seed = await ProviderRegistry.load(env);
      final entry = await seed.add(
        name: 'AIIN',
        baseUrl: 'https://api.aiin.by/v1',
        modelId: 'aiin_flash',
        kind: 'aiin',
      );
      final keyName = CustomProviderRegistry.keyNameFor(
        entry.baseUrl,
        providerName: entry.name,
      );
      final keys = SessionKeysStore.inMemory({keyName: 'sk-aiin-persisted'});
      final bootRegistry = await ProviderRegistry.load(env, sessionKeys: keys);

      final config = restorableBootConfig(
        connection: const LastConnection(
          providerKind: 'aiin',
          modelId: 'aiin_flash',
          baseUrl: 'https://api.aiin.by/v1',
        ),
        registry: bootRegistry,
        sessionKeysStore: keys,
      );

      expect(config, isNotNull);
      expect(config!.providerKind, 'aiin');
      expect(config.modelId, 'aiin_flash');
      expect(config.apiKey, 'sk-aiin-persisted');
    });
  });
}
