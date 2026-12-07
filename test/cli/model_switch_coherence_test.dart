// UT-1..UT-4 + REG-1 (gh-178): the pure coherence decision core — the
// switch-gate target parser, the cross-provider gate, the request-build
// gate, the refusal message contract, the restore gate, and the
// enumerated-space property sweep — tested WITHOUT driving the CLI.
//
// The wiring tests (IT-*) live in agent_cli_model_coherence_test.dart.
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('parseTypedModelTarget (UT-1, E2)', () {
    const activeProvider = 'copilot';
    const activeCustomName = 'copilot-acme';
    final activeIds = {'gemini-4-argon', 'gpt-4o', 'claude-sonnet'}.toSet();
    bool knownProvider(String name) => const {
      'kimi',
      'openai',
      'openrouter',
      'copilot',
      'copilot-acme',
    }.contains(name);

    ModelSwitchPlan parse(String input) => parseTypedModelTarget(
      input,
      activeProvider: activeProvider,
      activeCustomName: activeCustomName,
      activeModelIds: activeIds,
      isKnownProvider: knownProvider,
    );

    test('plain ids (no slash) stay on the current triple', () {
      final plan = parse('kimi-for-coding');
      expect(plan, isA<SameModelSwitch>());
      expect((plan as SameModelSwitch).modelId, 'kimi-for-coding');
    });

    test('the explicit ACTIVE-identity form strips to the bare id', () {
      // The numbered listing renders `copilot-acme/gemini-4-argon` —
      // typing it back must be a same-provider pick, not a provider hop.
      expect(parse('copilot-acme/gemini-4-argon'), isA<SameModelSwitch>());
      expect(
        (parse('copilot-acme/gemini-4-argon') as SameModelSwitch).modelId,
        'gemini-4-argon',
      );
      expect(parse('copilot/gpt-4o'), isA<SameModelSwitch>());
    });

    test('a vendor-prefixed id the active endpoint lists stays put (E2)', () {
      expect(parse('gemini-4-argon/extra'), isA<SameModelSwitch>());
    });

    test('a KNOWN other-provider prefix moves the WHOLE triple', () {
      // The incident shape: `kimi/kimi-for-coding` while copilot is
      // active must never ride the copilot triple.
      final plan = parse('kimi/kimi-for-coding');
      expect(plan, isA<CrossProviderSwitch>());
      final cross = plan as CrossProviderSwitch;
      expect(cross.provider, 'kimi');
      expect(cross.modelId, 'kimi-for-coding');
    });

    test('an unknown prefix passes through as a model id (coherent)', () {
      final plan = parse('vendor-x/some-model');
      expect(plan, isA<SameModelSwitch>());
      expect((plan as SameModelSwitch).modelId, 'vendor-x/some-model');
    });

    test('degenerate splits (leading/trailing slash) stay same-provider', () {
      expect(parse('/leading'), isA<SameModelSwitch>());
      expect(parse('trailing/'), isA<SameModelSwitch>());
    });

    test('openrouter vendor ids survive when the active endpoint lists '
        'them (E2 precedence 2)', () {
      // Active openrouter, cache lists `openai/gpt-4o` — the id reading
      // beats the provider reading.
      final plan = parseTypedModelTarget(
        'openai/gpt-4o',
        activeProvider: 'openrouter',
        activeCustomName: null,
        activeModelIds: {'openai/gpt-4o', 'anthropic/claude-4'}.toSet(),
        isKnownProvider: knownProvider,
      );
      expect(plan, isA<SameModelSwitch>());
      expect((plan as SameModelSwitch).modelId, 'openai/gpt-4o');
    });

    test('router actives with a COLD cache: rule 3 crosses to the vendor '
        'record — the documented trade-off', () {
      // Active openrouter, `/models` cache cold AND the id absent from
      // knownModelPresets: `google` parses as a known provider and the
      // whole triple moves to the google catalog endpoint/key. The
      // outcome is coherent and loudly printed (never the incident's
      // silent class), and rule 2 wins once the cache is warm — for
      // OpenRouter-style actives this is the accepted trade-off, see the
      // parseTypedModelTarget kdoc.
      final plan = parseTypedModelTarget(
        'google/gemini-2.5-flash',
        activeProvider: 'openrouter',
        activeCustomName: null,
        activeModelIds: <String>{},
        isKnownProvider: (name) => knownProvider(name) || name == 'google',
      );
      expect(plan, isA<CrossProviderSwitch>());
      final cross = plan as CrossProviderSwitch;
      expect(cross.provider, 'google');
      expect(cross.modelId, 'gemini-2.5-flash');
    });
  });

  group('crossProviderSwitchRefusal (UT-1, E1/E3)', () {
    test('unresolvable target provider refuses naming it (E1)', () {
      final refusal = crossProviderSwitchRefusal(
        providerName: 'kimi',
        targetResolvable: false,
        rolesMode: false,
        targetKeyResolved: false,
        targetKeySlot: null,
      );
      expect(refusal, isNotNull);
      expect(refusal!.message, contains('kimi'));
      expect(refusal.message, contains('/provider'));
      expect(refusal.fields, contains('provider'));
    });

    test('legacy wiring with no target key refuses up front (E3)', () {
      final refusal = crossProviderSwitchRefusal(
        providerName: 'kimi',
        targetResolvable: true,
        rolesMode: false,
        targetKeyResolved: false,
        targetKeySlot: 'FA_KEY_API_KIMI_COM',
      );
      expect(refusal, isNotNull);
      expect(refusal!.message, contains('/key set FA_KEY_API_KIMI_COM'));
      expect(refusal.fields, contains('key'));
    });

    test('roles mode with an unresolved key is allowed (request-time '
        'resolution handles it)', () {
      final refusal = crossProviderSwitchRefusal(
        providerName: 'kimi',
        targetResolvable: true,
        rolesMode: true,
        targetKeyResolved: false,
        targetKeySlot: null,
      );
      expect(refusal, isNull);
    });

    test('a resolved target key passes', () {
      expect(
        crossProviderSwitchRefusal(
          providerName: 'kimi',
          targetResolvable: true,
          rolesMode: false,
          targetKeyResolved: true,
          targetKeySlot: 'FA_KEY_API_KIMI_COM',
        ),
        isNull,
      );
    });
  });

  group('requestCoherenceRefusal (UT-2, UT-4)', () {
    RequestCoherenceInput coherent() => RequestCoherenceInput(
      modelProviderName: 'kimi',
      modelId: 'kimi-for-coding',
      baseUrl: 'https://api.kimi.com/coding/v1',
      identityKind: 'openai-completions',
      wiringKind: 'openai-completions',
      wiringKeyPresent: true,
      explicitToken: false,
      headerAuth: false,
      activeFamilyResolvesSameKey: true,
      foreignFamilyResolvesSameKey: false,
    );

    test('a coherent quadruple passes', () {
      expect(requestCoherenceRefusal(coherent()), isNull);
    });

    test('an unresolvable provider identity refuses naming the field', () {
      final input = RequestCoherenceInput(
        modelProviderName: 'copilot-acme',
        modelId: 'kimi-for-coding',
        baseUrl: 'https://api.enterprise.githubcopilot.com',
        identityKind: null,
        wiringKind: 'copilot',
        wiringKeyPresent: true,
        explicitToken: false,
        headerAuth: false,
        activeFamilyResolvesSameKey: false,
        foreignFamilyResolvesSameKey: false,
        mismatch: (
          problem:
              'model claims provider "copilot-acme" which does not '
              'resolve to a configured provider record',
          fields: ['provider'],
        ),
      );
      final refusal = requestCoherenceRefusal(input)!;
      expect(refusal.fields, ['provider']);
      expect(refusal.message, contains('copilot-acme'));
    });

    test('every wire-mismatch permutation over the fixture kinds refuses '
        'naming both sides (UT-2 matrix)', () {
      const kinds = ['openai-completions', 'anthropic', 'google', 'copilot'];
      for (final identity in kinds) {
        for (final wiring in kinds) {
          if (identity == wiring) continue;
          final input = RequestCoherenceInput(
            modelProviderName: 'kimi',
            modelId: 'kimi-for-coding',
            baseUrl: 'https://api.kimi.com/coding/v1',
            identityKind: identity,
            wiringKind: wiring,
            wiringKeyPresent: true,
            explicitToken: false,
            headerAuth: false,
            activeFamilyResolvesSameKey: true,
            foreignFamilyResolvesSameKey: false,
          );
          final refusal = requestCoherenceRefusal(input);
          expect(refusal, isNotNull, reason: '$identity vs $wiring');
          expect(refusal!.fields, containsAll(['provider', 'baseUrl']));
          expect(refusal.message, contains(identity));
          expect(refusal.message, contains(wiring));
        }
      }
    });

    test('a rejected binding refuses carrying the binding verdict', () {
      final input = RequestCoherenceInput(
        modelProviderName: 'google',
        modelId: 'gpt-4o',
        baseUrl: 'https://generativelanguage.googleapis.com',
        identityKind: 'google',
        wiringKind: 'google',
        bindingError: 'model "gpt-4o" is not a google-dialect id',
        wiringKeyPresent: true,
        explicitToken: false,
        headerAuth: false,
        activeFamilyResolvesSameKey: true,
        foreignFamilyResolvesSameKey: false,
      );
      final refusal = requestCoherenceRefusal(input)!;
      expect(refusal.fields, contains('model'));
      expect(refusal.message, contains('gpt-4o'));
    });

    test('the mixed-key tell refuses: key belongs to a foreign family '
        'while the active family resolves a different value (the incident '
        'shape)', () {
      final input = RequestCoherenceInput(
        modelProviderName: 'copilot',
        modelId: 'kimi-for-coding',
        baseUrl: 'https://api.enterprise.githubcopilot.com',
        identityKind: 'copilot',
        wiringKind: 'copilot',
        wiringKeyPresent: true,
        explicitToken: false,
        headerAuth: false,
        activeFamilyResolvesSameKey: false,
        foreignFamilyResolvesSameKey: true,
      );
      final refusal = requestCoherenceRefusal(input)!;
      expect(refusal.fields, containsAll(['key', 'baseUrl']));
      expect(refusal.message, contains('/provider'));
    });

    test('a key matching NO configured family never refuses (explicit '
        'tokens, OAuth blobs, synthetic test keys)', () {
      expect(
        requestCoherenceRefusal(coherent().copyWith(activeFamilySame: false)),
        isNull,
      );
    });

    test('explicit-token, header-auth and keyless wiring never refuse', () {
      expect(
        requestCoherenceRefusal(
          coherent().copyWith(explicitToken: true, activeFamilySame: false),
        ),
        isNull,
      );
      expect(
        requestCoherenceRefusal(
          coherent().copyWith(headerAuth: true, activeFamilySame: false),
        ),
        isNull,
      );
      expect(
        requestCoherenceRefusal(
          coherent().copyWith(keyPresent: false, activeFamilySame: false),
        ),
        isNull,
      );
    });
  });

  group('refusal message contract (UT-4, AC6)', () {
    test('messages name fields + repair, never "re-authorize", never key '
        'enumeration', () {
      final refusals = [
        const ModelCoherenceRefusal(
          problem: 'provider "kimi" is not configured',
          fields: ['provider'],
          repair: '/provider add',
        ),
        const ModelCoherenceRefusal(
          problem: 'no key resolved',
          fields: ['key'],
          repair: '/key set FA_KEY_API_KIMI_COM <value>',
        ),
        const ModelCoherenceRefusal(
          problem: 'wire mismatch',
          fields: ['provider', 'baseUrl'],
          repair: '/provider kimi',
        ),
      ];
      for (final refusal in refusals) {
        final message = refusal.message;
        expect(containsIgnoringCase(message, 're-authorize'), isFalse);
        expect(message, startsWith('model coherence refusal:'));
        expect(message, contains('—'));
        // Single line (E6).
        expect(message.contains('\n'), isFalse);
      }
    });
  });

  group('restoreGateDecision (UT-3)', () {
    test('a coherent persisted triple restores', () {
      final decision = restoreGateDecision(
        providerResolvable: true,
        bindingResolves: true,
        persistedModelId: 'kimi-for-coding',
        providerName: 'openai-completions',
        repairModelId: 'gpt-4o-mini',
      );
      expect(decision.verdict, RestoreGateVerdict.restore);
      expect(decision.refusal, isNull);
    });

    test('a mixed persisted triple auto-repairs WITH the diagnostic (OQ3)', () {
      final decision = restoreGateDecision(
        providerResolvable: true,
        bindingResolves: false,
        persistedModelId: 'gemini-4-argon',
        providerName: 'google',
        repairModelId: 'gemini-2.5-flash',
      );
      expect(decision.verdict, RestoreGateVerdict.repair);
      expect(decision.repairModelId, 'gemini-2.5-flash');
      expect(decision.refusal, isNotNull);
      expect(decision.refusal!.message, contains('gemini-4-argon'));
      expect(decision.refusal!.message, contains('google'));
      expect(decision.refusal!.message, contains('/provider'));
    });

    test('a deleted provider record refuses and names the conflict (E4)', () {
      final decision = restoreGateDecision(
        providerResolvable: false,
        bindingResolves: false,
        persistedModelId: 'kimi-for-coding',
        providerName: 'gone-provider',
        repairModelId: 'gpt-4o-mini',
      );
      expect(decision.verdict, RestoreGateVerdict.refuse);
      expect(decision.repairModelId, isNull);
      expect(decision.refusal!.message, contains('gone-provider'));
      expect(decision.refusal!.fields, ['provider']);
    });
  });

  group('REG-1 (property): the enumerated pick space is coherent (AC1)', () {
    // For EVERY model entry of EVERY provider fixture, EVERY active
    // identity and EVERY parse shape, the resolved plan is coherent — a
    // same-provider pick (the current triple kept) or a whole-triple
    // cross-provider switch (or a refusal). No reading of the enumerated
    // space produces a "switch the id only" answer for a foreign
    // provider: the silent-mixed state has no origin left.
    const fixtures = <String, Set<String>>{
      'kimi': {'kimi-for-coding', 'k3-256k'},
      'copilot': {'gemini-4-argon', 'gpt-5-copilot'},
      'openai': {'gpt-4o', 'openai/gpt-4o'},
    };
    const actives = ['kimi', 'copilot'];
    const customs = <String?>[null, 'copilot-acme'];
    const shapes = ['{provider}/{id}', '{id}', '{active}/{id}'];

    test('no enumerated pick resolves to a silent mixed state', () {
      for (final active in actives) {
        for (final custom in customs) {
          for (final entry in fixtures.entries) {
            for (final id in entry.value) {
              for (final shape in shapes) {
                final input = shape
                    .replaceFirst('{provider}', entry.key)
                    .replaceFirst('{id}', id)
                    .replaceFirst('{active}', active);
                final plan = parseTypedModelTarget(
                  input,
                  activeProvider: active,
                  activeCustomName: custom,
                  activeModelIds: fixtures[active]!,
                  isKnownProvider: fixtures.containsKey,
                );
                switch (plan) {
                  case SameModelSwitch(:final modelId):
                    // Coherent by definition: the active triple stays.
                    expect(modelId, isNotEmpty);
                  case CrossProviderSwitch(:final provider, :final modelId):
                    // The whole triple moves — the target must be a real
                    // switchable identity carrying that model id.
                    expect(fixtures.containsKey(provider), isTrue);
                    expect(fixtures[provider]!.contains(modelId), isTrue);
                  case RefusedSwitch():
                    // A refusal is a coherent outcome too.
                    break;
                }
              }
            }
          }
        }
      }
    });

    test('spot: the incident pick never lands on the copilot triple', () {
      final plan = parseTypedModelTarget(
        'kimi/kimi-for-coding',
        activeProvider: 'copilot',
        activeCustomName: null,
        activeModelIds: {'gemini-4-argon'}.toSet(),
        isKnownProvider: fixtures.containsKey,
      );
      expect(plan, isA<CrossProviderSwitch>());
      expect((plan as CrossProviderSwitch).provider, 'kimi');
    });
  });

  // UT-1b (gh-2493): the endpoint-aware active-binding verdict — pure
  // resolver over injected family facts.
  group('endpointFamilyResolvesKey (UT-1b, gh-2493)', () {
    // The shared trailing-slash normalization (one trailing slash).
    bool slashAware(String a, String b) {
      String norm(String u) =>
          u.endsWith('/') ? u.substring(0, u.length - 1) : u;
      return norm(a) == norm(b);
    }

    CoherenceFamilyKey fam(String kind, String url, String? key) =>
        (kind: kind, defaultBaseUrl: url, key: key);
    const openrouterUrl = 'https://openrouter.ai/api/v1';
    final families = [
      fam('openai-completions', openrouterUrl, 'or-key'),
      fam('openai-completions', 'https://api.openai.com/v1', 'oa-key'),
      fam('copilot', 'https://api.githubcopilot.com', 'cop-key'),
    ];

    bool resolves({
      required String baseUrl,
      String? identityKind = 'openai-completions',
      String key = 'or-key',
      List<CoherenceFamilyKey> withFamilies = const [],
    }) => endpointFamilyResolvesKey(
      key: key,
      baseUrl: baseUrl,
      identityKind: identityKind,
      families: withFamilies.isEmpty ? families : withFamilies,
      sameEndpoint: slashAware,
    );

    test('the endpoint-compatible family resolving the key is ACTIVE', () {
      // The gh-2493 shape: the legacy-alias model (`openai`) riding the
      // OpenRouter default URL, key resolved by OpenRouter's own family.
      expect(
        resolves(baseUrl: openrouterUrl),
        isTrue,
        reason: 'the family owning the request endpoint holds the session key',
      );
    });

    test('a family whose DEFAULT endpoint differs never matches (no '
        'custom-endpoint hijack)', () {
      expect(resolves(baseUrl: 'https://api.acme.example/v1'), isFalse);
      expect(resolves(baseUrl: 'https://openrouter.ai/api/v2'), isFalse);
    });

    test('the one-trailing-slash twin of a default endpoint matches (the '
        'shared sameEndpoint normalization)', () {
      expect(resolves(baseUrl: '$openrouterUrl/'), isTrue);
    });

    test('a DIFFERENT key value is not active', () {
      expect(resolves(baseUrl: openrouterUrl, key: 'other-key'), isFalse);
    });

    test('a key no family resolves is not active (unknown keys are '
        'handled by the conservative arm, never here)', () {
      expect(
        resolves(
          baseUrl: openrouterUrl,
          key: 'probe-own-key',
          withFamilies: [
            fam('openai-completions', openrouterUrl, null),
            ...families.skip(1),
          ],
        ),
        isFalse,
      );
    });

    test('a wire-INCOMPATIBLE family owning the endpoint does not '
        'validate the key', () {
      expect(
        resolves(
          baseUrl: 'https://api.githubcopilot.com',
          identityKind: 'openai-completions',
          key: 'cop-key',
        ),
        isFalse,
        reason:
            'a copilot-kind family must not validate an '
            'openai-completions identity',
      );
    });

    test('an unresolvable identity (null kind) is never active', () {
      expect(resolves(baseUrl: openrouterUrl, identityKind: null), isFalse);
    });
  });

  // UT-2 (gh-2493 AC5/AC6): the headless-surface repair wording — pure
  // formatting over explicit inputs.
  group('headlessCoherenceRepair + messageWithRepair (UT-2, gh-2493)', () {
    const keyRefusalFields = ['key', 'baseUrl'];
    test('the key-mismatch remedy names the endpoint key env and the '
        'FA_PROVIDER_* declaration', () {
      final repair = headlessCoherenceRepair(
        providerSpelling: 'openai-completions',
        modelId: 'z-ai/glm-4.6',
        baseUrl: 'https://openrouter.ai/api/v1',
        keyMismatch: true,
        keyEnvName: 'OPENROUTER_API_KEY',
      );
      expect(repair, contains('OPENROUTER_API_KEY'));
      expect(repair, contains('FA_PROVIDER_TYPE=openai-completions'));
      expect(repair, contains('FA_PROVIDER_CONFIG'));
      expect(repair, contains('"apiKeyEnvVar":"OPENROUTER_API_KEY"'));
    });

    test('the identity/binding remedy names --provider/--model/--base-url '
        'flags', () {
      final repair = headlessCoherenceRepair(
        providerSpelling: 'openai-completions',
        modelId: 'z-ai/glm-4.6',
        baseUrl: 'https://openrouter.ai/api/v1',
        keyMismatch: false,
      );
      expect(repair, contains('--provider openai-completions'));
      expect(repair, contains('--model z-ai/glm-4.6'));
      expect(repair, contains('--base-url https://openrouter.ai/api/v1'));
    });

    test('no headless remedy is a slash-command instruction', () {
      final remedies = [
        headlessCoherenceRepair(
          providerSpelling: 'openai-completions',
          modelId: 'm',
          baseUrl: 'https://openrouter.ai/api/v1',
          keyMismatch: true,
          keyEnvName: 'OPENROUTER_API_KEY',
        ),
        headlessCoherenceRepair(
          providerSpelling: 'openai-completions',
          modelId: 'm',
          baseUrl: 'https://openrouter.ai/api/v1',
          keyMismatch: true,
          keyEnvName: null,
        ),
        headlessCoherenceRepair(
          providerSpelling: 'openai-completions',
          modelId: 'm',
          baseUrl: 'https://openrouter.ai/api/v1',
          keyMismatch: false,
        ),
      ];
      for (final remedy in remedies) {
        expect(remedy, isNot(contains('/provider')));
        expect(remedy, isNot(contains('/model')));
        expect(remedy, isNot(contains('/key')));
      }
    });

    test('messageWithRepair re-renders the refusal with the given repair, '
        'and `message` is its pass-through (interactive text unchanged)', () {
      const refusal = ModelCoherenceRefusal(
        problem:
            'the session key was resolved for a DIFFERENT provider '
            'family',
        fields: keyRefusalFields,
        repair: '/provider kimi — then /model <id>',
      );
      expect(refusal.messageWithRepair(refusal.repair), refusal.message);
      final headless = refusal.messageWithRepair(
        'restart with the key env this endpoint owns',
      );
      expect(headless, contains('model coherence refusal'));
      expect(headless, contains('restart with the key env this endpoint owns'));
      expect(headless, isNot(contains('/provider')));
    });

    test('no secret-shaped value is interpolated (AC6)', () {
      const sentinel = 'sk-super-secret-value-gh2493';
      final repair = headlessCoherenceRepair(
        providerSpelling: 'openai-completions',
        modelId: 'z-ai/glm-4.6',
        baseUrl: 'https://openrouter.ai/api/v1',
        keyMismatch: true,
        keyEnvName: 'OPENROUTER_API_KEY',
      );
      expect(repair, isNot(contains(sentinel)));
    });
  });
}

bool containsIgnoringCase(String haystack, String needle) =>
    haystack.toLowerCase().contains(needle.toLowerCase());

extension on RequestCoherenceInput {
  // Test shorthand: rebuild with single verdicts flipped.
  RequestCoherenceInput copyWith({
    bool? explicitToken,
    bool? headerAuth,
    bool? keyPresent,
    bool? activeFamilySame,
  }) => RequestCoherenceInput(
    modelProviderName: modelProviderName,
    modelId: modelId,
    baseUrl: baseUrl,
    identityKind: identityKind,
    wiringKind: wiringKind,
    wiringKeyPresent: keyPresent ?? wiringKeyPresent,
    explicitToken: explicitToken ?? this.explicitToken,
    headerAuth: headerAuth ?? this.headerAuth,
    activeFamilyResolvesSameKey:
        activeFamilySame ?? activeFamilyResolvesSameKey,
    foreignFamilyResolvesSameKey: foreignFamilyResolvesSameKey,
  );
}
