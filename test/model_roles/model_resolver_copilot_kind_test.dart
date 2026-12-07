import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// gh-2602 — role chains carry the credential's real provider kind.
///
/// The boot-time sanity rule: a chain entry pairing a Copilot credential
/// (a `*.githubcopilot.com` baseUrl or a `FA_KEY_COPILOT_*` key slot) with
/// a non-copilot provider kind cannot authenticate — the `ghu_` OAuth
/// token would ride as a static Bearer with no token exchange and no
/// `proxy-ep` host derivation. The resolver warns ONCE at boot (one
/// aggregated line naming every affected role) and self-heals the serving
/// spec to copilot; the ref's baseUrl/keyName/model fields ride unchanged.
/// Records the adapter kinds the resolver hands its stream factory.
class _KindRecorder {
  final kinds = <String>[];

  StreamFunction call(String kind, String apiKey) =>
      (model, context, {cancelToken}) {
        kinds.add(kind);
        final stream = AssistantMessageEventStream();
        stream.end();
        return stream;
      };
}

void main() {
  const entryKeyName = 'FA_KEY_COPILOT_COPILOT_ULADZIMIR_KLYSHEVICH_EPAM';

  _KindRecorder kindRecorder() => _KindRecorder();

  ModelRolesResolver resolverFor(
    Map<String, List<ModelRef>> roles,
    _KindRecorder recorded, {
    List<CustomProviderEntry> customProviders = const [],
  }) {
    return ModelRolesResolver(
      config: ModelRolesConfig(roles: roles),
      secrets: {entryKeyName: 'ghu_test', 'OPENAI_API_KEY': 'sk-o'},
      customProviders: customProviders,
      streamFactory: recorded.call,
    );
  }

  test('AC3: copilot host + provider openai warns once and serves as '
      'copilot', () {
    final recorded = kindRecorder();
    final resolver = resolverFor({
      'default': const [
        ModelRef(
          provider: 'openai',
          modelId: 'gemini-4-carbon',
          baseUrl: 'https://api.enterprise.githubcopilot.com',
          apiKeyName: entryKeyName,
        ),
      ],
    }, recorded);

    // Exactly one aggregated warning naming the role and the fix.
    expect(resolver.copilotChainWarning, isNotNull);
    expect(resolver.copilotChainWarning, contains('role default'));
    expect(resolver.copilotChainWarning, contains('provider openai'));
    expect(resolver.copilotChainWarning, contains('copilot'));
    expect(
      resolver.copilotChainWarning!.split('\n'),
      hasLength(1),
      reason: 'one warning line',
    );
    // E6: the warning names the role and the kind — never the stored
    // credential value (byte-scan).
    expect(resolver.copilotChainWarning, isNot(contains('ghu_test')));

    // The serving half: the entry builds through the copilot adapter.
    final entry = resolver.chainFor('default')!.single;
    expect(entry.model.provider, 'copilot');
    expect(entry.model.id, 'gemini-4-carbon');
    expect(entry.model.baseUrl, 'https://api.enterprise.githubcopilot.com');
    entry.streamForKey('ghu_test')(entry.model, const Context(messages: []));
    expect(recorded.kinds, ['copilot']);
  });

  test('AC4: copilot key slot + non-githubcopilot baseUrl (proxy) fires '
      'the key-name rule; the proxy stays as baseUrl', () {
    final recorded = kindRecorder();
    const proxy = 'https://copilot-proxy.corp.example.com/v1';
    final resolver = resolverFor({
      'default': const [
        ModelRef(
          provider: 'openai',
          modelId: 'gemini-4-carbon',
          baseUrl: proxy,
          apiKeyName: entryKeyName,
        ),
      ],
    }, recorded);

    expect(resolver.copilotChainWarning, isNotNull);
    expect(resolver.copilotChainWarning, contains('role default'));
    final entry = resolver.chainFor('default')!.single;
    expect(entry.model.provider, 'copilot');
    expect(entry.model.baseUrl, proxy, reason: 'the proxy stays as baseUrl');
    entry.streamForKey('ghu_test')(entry.model, const Context(messages: []));
    expect(recorded.kinds, ['copilot']);
  });

  test('E4: two roles on the same credential list together in ONE line', () {
    final resolver = resolverFor({
      'default': const [
        ModelRef(
          provider: 'openai',
          modelId: 'gemini-4-carbon',
          baseUrl: 'https://api.enterprise.githubcopilot.com',
          apiKeyName: entryKeyName,
        ),
      ],
      'smol': const [
        ModelRef(
          provider: 'openai',
          modelId: 'gemini-flash',
          baseUrl: 'https://api.enterprise.githubcopilot.com',
          apiKeyName: entryKeyName,
        ),
      ],
      'plan': const [ModelRef(provider: 'anthropic', modelId: 'claude-plan')],
    }, kindRecorder());

    final warning = resolver.copilotChainWarning!;
    expect(warning.split('\n'), hasLength(1));
    expect(warning, contains('default, smol'));
    expect(warning, isNot(contains('plan')));
  });

  test('E1: a correct copilot chain (PAT mode) never fires the rule', () {
    final resolver = resolverFor({
      'default': const [
        ModelRef(
          provider: 'copilot',
          modelId: 'gemini-4-carbon',
          baseUrl: 'https://api.enterprise.githubcopilot.com',
          apiKeyName: entryKeyName,
        ),
      ],
    }, kindRecorder());

    expect(resolver.copilotChainWarning, isNull);
    expect(resolver.chainFor('default')!.single.model.provider, 'copilot');
  });

  test('AC7: a chain via the registry leg (entry apiType copilot) does '
      'not fire — the rule keys on the effective kind', () {
    final entry = CustomProviderEntry(
      name: 'copilot-work',
      apiType: 'copilot',
      baseUrl: 'https://api.enterprise.githubcopilot.com',
      modelId: 'gemini-4-carbon',
      keyName: entryKeyName,
    );
    final resolver = resolverFor(
      {
        'default': const [
          ModelRef(provider: 'copilot-work', modelId: 'gemini-4-carbon'),
        ],
      },
      kindRecorder(),
      customProviders: [entry],
    );

    expect(resolver.copilotChainWarning, isNull);
    expect(resolver.chainFor('default')!.single.model.provider, 'copilot');
  });

  test('AC6: non-Copilot chains stay byte-identical — no warning, same '
      'serving', () {
    final recorded = kindRecorder();
    final resolver = resolverFor({
      'default': const [
        ModelRef(provider: 'openai', modelId: 'gpt-x'),
        ModelRef(
          provider: 'openai',
          modelId: 'gw',
          baseUrl: 'https://gateway.example.com/v1',
        ),
      ],
    }, recorded);

    expect(resolver.copilotChainWarning, isNull);
    final chain = resolver.chainFor('default')!;
    expect(chain[0].model.provider, 'openai');
    expect(chain[1].model.provider, 'openai');
    chain[0].streamForKey('sk-o')(chain[0].model, const Context(messages: []));
    expect(recorded.kinds, ['openai-completions']);
  });

  test('registry leg: a ref naming an entry with apiType openai on a '
      'Copilot entry baseUrl fires the warning (the serving self-heal is '
      'not silent anymore)', () {
    final recorded = kindRecorder();
    final entry = CustomProviderEntry(
      name: 'gateway-entry',
      apiType: 'openai',
      baseUrl: 'https://api.enterprise.githubcopilot.com',
      modelId: 'gemini-4-carbon',
      keyName: entryKeyName,
    );
    final resolver = resolverFor(
      {
        'default': const [
          // The ref itself carries NO Copilot markers — the ENTRY's
          // baseUrl/keyName are the credential (the same legs
          // `_throughCustomEntry` folds in at serving time).
          ModelRef(provider: 'gateway-entry', modelId: 'gemini-4-carbon'),
        ],
      },
      recorded,
      customProviders: [entry],
    );

    expect(resolver.copilotChainWarning, isNotNull);
    expect(resolver.copilotChainWarning, contains('role default'));
    // Serving heals exactly as before — the warning rides alongside it.
    expect(resolver.chainFor('default')!.single.model.provider, 'copilot');
  });

  test('a host merely ENDING in githubcopilot.com is not a Copilot '
      'credential — no warning, serving stays generic', () {
    final recorded = kindRecorder();
    final resolver = resolverFor({
      'default': const [
        ModelRef(
          provider: 'openai',
          modelId: 'gpt-x',
          baseUrl: 'https://notgithubcopilot.com/v1',
        ),
        ModelRef(
          provider: 'openai',
          modelId: 'gpt-y',
          baseUrl: 'https://fakegithubcopilot.com',
        ),
      ],
    }, recorded);

    expect(resolver.copilotChainWarning, isNull);
    final chain = resolver.chainFor('default')!;
    expect(chain[0].model.provider, 'openai');
    expect(chain[1].model.provider, 'openai');
    chain[0].streamForKey('sk-o')(chain[0].model, const Context(messages: []));
    expect(recorded.kinds, ['openai-completions']);
  });

  test('E4 variant: roles riding DIFFERENT providers name every distinct '
      'provider in the one aggregated line', () {
    final resolver = resolverFor({
      'default': const [
        ModelRef(
          provider: 'openai',
          modelId: 'gemini-4-carbon',
          baseUrl: 'https://api.enterprise.githubcopilot.com',
          apiKeyName: entryKeyName,
        ),
      ],
      'smol': const [
        ModelRef(
          provider: 'azure',
          modelId: 'gemini-flash',
          baseUrl: 'https://api.enterprise.githubcopilot.com',
          apiKeyName: entryKeyName,
        ),
      ],
    }, kindRecorder());

    final warning = resolver.copilotChainWarning!;
    expect(warning.split('\n'), hasLength(1));
    expect(warning, contains('default, smol'));
    expect(
      warning,
      contains('provider openai, azure'),
      reason:
          'azure is not reported as openai — every distinct provider '
          'is named',
    );
  });
}
