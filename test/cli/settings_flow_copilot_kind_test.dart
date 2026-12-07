import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// gh-2602 — kind-preserving role-chain writers (AC1/AC2) + non-Copilot
/// byte-identity (AC6).
///
/// Every roles-chain write carries the credential's real provider kind: a
/// candidate pairing a Copilot host / `FA_KEY_COPILOT_*` key slot with a
/// non-copilot provider is written as `copilot` — never as the generic
/// OpenAI-compatible identity that serves the `ghu_` token as a static
/// Bearer. Non-Copilot writes stay byte-identical.
void main() {
  late MemoryExecutionEnv env;
  late FakeCliIO io;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    io = FakeCliIO();
  });

  tearDown(() {
    io.close();
  });

  const enterpriseUrl = 'https://api.enterprise.githubcopilot.com';
  const copilotKeyName = 'FA_KEY_COPILOT_COPILOT_WORK';

  CustomProviderRegistry registryWithCopilotEntry() => CustomProviderRegistry([
    CustomProviderEntry(
      name: 'copilot-work',
      apiType: 'copilot',
      baseUrl: enterpriseUrl,
      modelId: 'gemini-4-carbon',
      keyName: copilotKeyName,
    ),
  ]);

  AgentCli cliFor(
    StreamFunction streamFunction, {
    Model? model,
    ModelRolesResolver? modelRolesResolver,
    CustomProviderRegistry? customProviders,
    SecureKeyCache? secureKeys,
    Future<List<String>> Function(String baseUrl, {required String apiKey})?
    modelsFetcher,
    String providerKind = 'copilot',
  }) {
    return AgentCli(
      config: AgentCliConfig(
        model:
            model ??
            Model(
              id: 'gemini-4-carbon',
              api: 'openai-completions',
              provider: 'copilot',
              baseUrl: enterpriseUrl,
              contextWindow: 264000,
              maxTokens: 64000,
            ),
        apiKey: 'ghu_test',
        env: env,
        sessionRoot: '/sessions',
        customProviders: customProviders,
        secureKeys: secureKeys,
        modelsFetcher: modelsFetcher,
        modelRolesResolver: modelRolesResolver,
        providerKind: providerKind,
        envVarValue: (_) => null,
      ),
      io: io,
      streamFunction: streamFunction,
    );
  }

  test('AC2: the agent-models pick on a saved copilot entry writes '
      'provider copilot into the role chain', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(roles: const {}),
      secrets: const {},
    );
    final keys = FakeSecureKeyStore()..map[copilotKeyName] = 'ghu_test';
    final secureKeys = SecureKeyCache(keys);
    await secureKeys.preload(keys.map.keys.toList());
    final cli = cliFor(
      fake.call,
      modelRolesResolver: resolver,
      customProviders: registryWithCopilotEntry(),
      secureKeys: secureKeys,
    );
    final run = cli.run();

    final flow = cli.startAgentModelFlow();
    await io.out.waitUntilContains('1) Quick model (smol)');
    io.sendLine('1'); // the smol role
    await io.out.waitUntilContains('1) Pick a model');
    io.sendLine('1'); // set
    await io.out.waitUntilContains('1) copilot-work');
    io.sendLine('1'); // the saved copilot entry
    await io.out.waitUntilContains("model id (empty keeps 'gemini-4-carbon')");
    io.sendLine(''); // keep the entry's model id
    await io.out.waitUntilContains('role smol →');
    await flow;
    io.sendLine('/exit');
    await run;

    final chain = resolver.config.roles['smol'];
    expect(chain, isNotNull);
    expect(chain!.single.provider, 'copilot');
    expect(chain.single.modelId, 'gemini-4-carbon');
    expect(chain.single.baseUrl, enterpriseUrl);
    expect(chain.single.apiKeyName, copilotKeyName);
  });

  test('a host merely ENDING in githubcopilot.com is NOT a Copilot '
      'credential — the write stays byte-identical (no dot boundary, no '
      'flip)', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    const typoUrl = 'https://notgithubcopilot.com/v1';
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(roles: const {}),
      secrets: const {'OPENAI_API_KEY': 'sk-o'},
    );
    // A self-hosted gateway whose host merely ends with the Copilot
    // suffix: not a Copilot credential — the pick must keep the generic
    // provider byte-identically.
    final registry = CustomProviderRegistry([
      CustomProviderEntry(
        name: 'typo-gateway',
        apiType: 'openai',
        baseUrl: typoUrl,
        modelId: 'gpt-x',
        keyName: 'FA_KEY_NOTGITHUBCOPILOT_COM',
      ),
    ]);
    final cli = cliFor(
      fake.call,
      modelRolesResolver: resolver,
      customProviders: registry,
      providerKind: 'openai-completions',
    );
    final run = cli.run();

    final flow = cli.startAgentModelFlow();
    await io.out.waitUntilContains('1) Quick model (smol)');
    io.sendLine('1'); // the smol role
    await io.out.waitUntilContains('1) Pick a model');
    io.sendLine('1'); // set
    await io.out.waitUntilContains('1) typo-gateway');
    io.sendLine('1'); // the saved entry
    await io.out.waitUntilContains("model id (empty keeps 'gpt-x')");
    io.sendLine(''); // keep the entry's model id
    await io.out.waitUntilContains('role smol →');
    await flow;
    io.sendLine('/exit');
    await run;

    final chain = resolver.config.roles['smol']!;
    expect(chain.single.provider, 'openai', reason: 'no flip, no write');
    expect(chain.single.baseUrl, typoUrl);
    expect(resolver.copilotChainWarning, isNull);
  });

  test('E2: a generic-openai saved entry on a Copilot credential writes '
      'provider copilot', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(roles: const {}),
      secrets: const {},
    );
    final keys = FakeSecureKeyStore()..map[copilotKeyName] = 'ghu_test';
    final secureKeys = SecureKeyCache(keys);
    await secureKeys.preload(keys.map.keys.toList());
    // A saved entry whose apiType rides the generic OpenAI-compatible
    // spec but whose endpoint + key slot name a Copilot credential.
    final registry = CustomProviderRegistry([
      CustomProviderEntry(
        name: 'copilot-front',
        apiType: 'openai',
        baseUrl: enterpriseUrl,
        modelId: 'gemini-4-carbon',
        keyName: copilotKeyName,
      ),
    ]);
    final cli = cliFor(
      fake.call,
      modelRolesResolver: resolver,
      customProviders: registry,
      secureKeys: secureKeys,
    );
    final run = cli.run();

    final flow = cli.startAgentModelFlow();
    await io.out.waitUntilContains('1) Quick model (smol)');
    io.sendLine('1'); // the smol role
    await io.out.waitUntilContains('1) Pick a model');
    io.sendLine('1'); // set
    await io.out.waitUntilContains('1) copilot-front');
    io.sendLine('1'); // the saved entry
    await io.out.waitUntilContains("model id (empty keeps 'gemini-4-carbon')");
    io.sendLine(''); // keep the entry's model id
    await io.out.waitUntilContains('role smol →');
    await flow;
    io.sendLine('/exit');
    await run;

    final chain = resolver.config.roles['smol']!;
    expect(
      chain.single.provider,
      'copilot',
      reason:
          'the written ref must carry the credential kind, not the '
          'generic spec name the entry rode',
    );
  });

  test('the /model re-pin onto a mismatched serving chain writes copilot '
      '(the gh-2602 evidence path)', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    // The session booted through the mismatched chain: the serving model
    // reports the generic openai identity on the Copilot enterprise host.
    // An AUX-only resolver: the default role is unpinned, so the CLI
    // keeps the legacy wiring and the session's live model reports the
    // mismatched openai identity the pre-fix boot served.
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: {
          'smol': [
            const ModelRef(
              provider: 'openai',
              modelId: 'gemini-4-carbon',
              baseUrl: enterpriseUrl,
              apiKeyName: copilotKeyName,
            ),
          ],
        },
      ),
      secrets: {copilotKeyName: 'ghu_test'},
    );
    final cli = cliFor(
      fake.call,
      modelRolesResolver: resolver,
      model: Model(
        id: 'gemini-4-carbon',
        api: 'openai-completions',
        provider: 'openai',
        baseUrl: enterpriseUrl,
        contextWindow: 264000,
        maxTokens: 64000,
      ),
      providerKind: 'openai-completions',
    );
    final run = cli.run();

    io.sendLine('/model gemini-flash');
    await io.out.waitUntilContains('switched model to gemini-flash');
    io.sendLine('/exit');
    await run;

    final ref = resolver.config.roles['default']!.single;
    expect(
      ref.provider,
      'copilot',
      reason:
          'the re-pin must carry the credential kind, not the '
          'mismatched serving identity it inherited',
    );
    expect(ref.modelId, 'gemini-flash');
    expect(ref.baseUrl, enterpriseUrl);
  });

  test('AC6: a non-Copilot /model re-pin stays byte-identical '
      '(provider openai, endpoint slot key)', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    const gatewayUrl = 'https://gateway.example.com/v1';
    // Aux-only resolver — the default role is written by the /model
    // re-pin itself (the legacy wiring's model stays live).
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: {
          'smol': [
            const ModelRef(
              provider: 'openai',
              modelId: 'gpt-x',
              baseUrl: gatewayUrl,
              apiKeyName: 'FA_KEY_GATEWAY_EXAMPLE_COM',
            ),
          ],
        },
      ),
      secrets: const {
        'FA_KEY_GATEWAY_EXAMPLE_COM': 'sk-gw',
        'OPENAI_API_KEY': 'sk-o',
      },
    );
    final cli = cliFor(
      fake.call,
      modelRolesResolver: resolver,
      model: Model(
        id: 'gpt-x',
        api: 'openai-completions',
        provider: 'openai',
        baseUrl: gatewayUrl,
        contextWindow: 200000,
        maxTokens: 16384,
      ),
      providerKind: 'openai-completions',
    );
    final run = cli.run();

    io.sendLine('/model gpt-next');
    await io.out.waitUntilContains('switched model to gpt-next');
    io.sendLine('/exit');
    await run;

    final ref = resolver.config.roles['default']!.single;
    expect(ref.provider, 'openai');
    expect(ref.baseUrl, gatewayUrl);
    expect(resolver.copilotChainWarning, isNull);
  });

  test('AC3/E4: the boot notice channel prints the resolver sanity warning '
      'once, naming the role and the fix', () async {
    final fake = FakeStreamFunction([]);
    const enterpriseUrl = 'https://api.enterprise.githubcopilot.com';
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: {
          'default': [
            const ModelRef(
              provider: 'openai',
              modelId: 'gemini-4-carbon',
              baseUrl: enterpriseUrl,
              apiKeyName: copilotKeyName,
            ),
          ],
        },
      ),
      secrets: {copilotKeyName: 'ghu_test'},
    );
    final cli = cliFor(fake.call, modelRolesResolver: resolver);
    final run = cli.run();
    var printed = false;
    for (var i = 0; i < 2000 && !printed; i++) {
      printed = io.out.toString().contains(
        'Copilot credential with provider openai',
      );
      if (!printed) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
    expect(
      printed,
      isTrue,
      reason:
          'the sanity warning must reach the IO stream (line mode), '
          'never stderr only',
    );
    expect(
      RegExp('role default.*copilot', dotAll: true).hasMatch(io.out.toString()),
      isTrue,
    );
    io.sendLine('/exit');
    await run;
  });
}
