/// A role written as the generic `openai-completions` kind with its own
/// endpoint must resolve to the plain openai spec — NOT OpenRouter: the
/// OpenRouter labelling put `x-session-id` on the wire, which every
/// non-OpenRouter gateway (e.g. api.aiin.by) rejects at CORS preflight and
/// the browser surfaces as `Failed to fetch`.
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  test('openai-completions role with a custom baseUrl is not labelled '
      'openrouter', () {
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: {
          'subagent': [
            const ModelRef(
              provider: 'openai-completions',
              baseUrl: 'https://api.aiin.by/v1',
              modelId: 'aiin/aiin_flash',
            ),
          ],
        },
      ),
      secrets: const {'FA_KEY_API_AIIN_BY': 'sk-test'},
      streamFactory: (kind, apiKey) =>
          (model, context, {cancelToken}) => AssistantMessageEventStream(),
    );
    final resolved = resolver.resolveRole('subagent')!;
    expect(resolved.model.provider, isNot('openrouter'));
    expect(resolved.model.baseUrl, 'https://api.aiin.by/v1');
  });

  test('openai-completions role without a baseUrl keeps the OpenRouter '
      'spec (legacy default)', () {
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: {
          'default': [
            const ModelRef(
              provider: 'openai-completions',
              modelId: 'meta-llama/llama-3',
            ),
          ],
        },
      ),
      secrets: const {'OPENROUTER_API_KEY': 'sk-or-test'},
      streamFactory: (kind, apiKey) =>
          (model, context, {cancelToken}) => AssistantMessageEventStream(),
    );
    final resolved = resolver.resolveRole('default')!;
    expect(resolved.model.provider, 'openrouter');
  });

  test('custom-endpoint generic role still accepts OPENROUTER_API_KEY', () {
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: {
          'smol': [
            const ModelRef(
              provider: 'openai-completions',
              baseUrl: 'https://gateway.example/v1',
              modelId: 'custom-model',
            ),
          ],
        },
      ),
      secrets: const {'OPENROUTER_API_KEY': 'sk-or-test'},
      streamFactory: (kind, apiKey) =>
          (model, context, {cancelToken}) => AssistantMessageEventStream(),
    );
    final resolved = resolver.resolveRole('smol')!;
    expect(resolved.model.provider, isNot('openrouter'));
    expect(resolved.model.baseUrl, 'https://gateway.example/v1');
  });
}
