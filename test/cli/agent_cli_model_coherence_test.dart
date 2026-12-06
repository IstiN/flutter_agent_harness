// IT-1..IT-4 / REG-1..REG-3 (gh-178): the coherence gates driven against
// the CLI — typed, numbered and picker switch paths over a ≥2-provider
// candidate space with overlapping-looking ids, the request-build refusal
// with zero requests issued, the restore gate, and the full 2026-10-22
// incident replay.
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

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

  /// The incident-shaped fixture: a saved Copilot entry (enterprise
  /// endpoint, its own key slot) is ACTIVE, and kimi is reachable as an
  /// env-keyed catalog provider (KIMI_API_KEY in the environment) whose
  /// `/models` answer overlaps nothing with the copilot entry's.
  Future<(AgentCli, FakeStreamFunction)> incidentCli({
    String? kimiEnvKey,
    String entryApiType = 'copilot',
    String bootProvider = 'copilot',
    bool rideCatalogStream = false,
    Future<List<String>> Function(String baseUrl, {required String apiKey})?
    modelsFetcher,
    Model? bootModel,
  }) async {
    final store = FakeSecureKeyStore()
      ..map['FA_KEY_COPILOT_ACME'] = 'copilot-key';
    // KIMI's key rides the ENVIRONMENT (env-keyed catalog provider, no
    // saved entry) — a store twin would make the env value non-genuine
    // and hide the kimi rows from the picker.
    final envVars = <String, String>{'KIMI_API_KEY': ?kimiEnvKey};
    final cache = SecureKeyCache(store);
    await cache.preload(store.map.keys.toList());
    final registry = CustomProviderRegistry([
      CustomProviderEntry(
        name: 'copilot-acme',
        apiType: entryApiType,
        baseUrl: 'https://api.enterprise.githubcopilot.com',
        keyName: 'FA_KEY_COPILOT_ACME',
        modelId: 'gemini-4-argon',
      ),
    ]);
    final fake = FakeStreamFunction([
      textTurn('ok-1'),
      textTurn('ok-2'),
      textTurn('ok-3'),
      textTurn('ok-4'),
      textTurn('ok-5'),
    ]);
    final cli = AgentCli(
      config: AgentCliConfig(
        model:
            bootModel ??
            Model(
              id: 'gemini-4-argon',
              api: 'openai-completions',
              provider: bootProvider,
              baseUrl: 'https://api.enterprise.githubcopilot.com',
              contextWindow: 1000000,
              maxTokens: 32768,
            ),
        apiKey: 'copilot-key',
        env: env,
        sessionRoot: '/sessions',
        envVarValue: (name) => envVars[name] ?? store.map[name],
        envVarIsSet: (name) =>
            envVars.containsKey(name) || store.map.containsKey(name),
        secureKeys: cache,
        customProviders: registry,
        activeCustomName: 'copilot-acme',
        modelsFetcher: modelsFetcher,
        providerKind: 'copilot',
        // rideCatalogStream: the message turn flows through the REAL
        // stream factory (`_catalogStreamFunction` → the G2 wrapper →
        // the fake inner), so the test observes the wiring a switch
        // actually builds.
        catalogStreamOverride: rideCatalogStream
            ? (kind, key) => fake.call
            : null,
      ),
      io: io,
      streamFunction: rideCatalogStream ? null : fake.call,
    );
    return (cli, fake);
  }

  // Returns the UNAWAITED run future (await would flatten and deadlock
  // against the /exit each test sends before awaiting it).
  Future<Future<void>> boot(AgentCli cli) {
    final run = cli.run();
    return waitForIt(
      () => !cli.isBusy && io.out.toString().isNotEmpty,
    ).then((_) => run);
  }

  group('IT-1: every switch path resolves the whole triple (AC1)', () {
    test('typed `/model kimi/kimi-for-coding` switches provider + endpoint '
        '+ key family, not just the id', () async {
      final fetches = <String>[];
      final (cli, fake) = await incidentCli(
        kimiEnvKey: 'kimi-key',
        modelsFetcher: (baseUrl, {required apiKey}) async {
          fetches.add(baseUrl);
          return baseUrl.contains('kimi')
              ? const ['kimi-for-coding', 'k3-256k']
              : const ['gemini-4-argon'];
        },
      );
      final run = await boot(cli);

      io.sendLine('/model kimi/kimi-for-coding');
      await waitForIt(() => cli.agent.state.model.provider == 'kimi');
      io.sendLine('/exit');
      await run;

      // The whole quadruple moved (provider + endpoint + key family).
      expect(cli.agent.state.model.id, 'kimi-for-coding');
      expect(cli.agent.state.model.provider, 'kimi');
      expect(cli.agent.state.model.baseUrl, 'https://api.kimi.com/coding/v1');
    });

    test(
      'numbered pick of a cross-provider row moves the whole triple',
      () async {
        final (cli, _) = await incidentCli(
          kimiEnvKey: 'kimi-key',
          entryApiType: 'openai',
          bootProvider: 'openai',
          modelsFetcher: (baseUrl, {required apiKey}) async =>
              baseUrl.contains('kimi')
              ? const ['kimi-for-coding', 'k3-256k']
              : const ['gemini-4-argon'],
        );
        final run = await boot(cli);

        io.sendLine('/models');
        await io.out.waitUntilContains('kimi/kimi-for-coding');
        final output = io.out.toString();
        final kimiRow = output
            .split('\n')
            .firstWhere(
              (line) => line.contains('kimi/kimi-for-coding'),
              orElse: () => fail('no kimi row listed:\n$output'),
            );
        final number = RegExp(
          r'(\d+)\)\s+kimi/kimi-for-coding',
        ).firstMatch(kimiRow)?.group(1);
        expect(number, isNotNull, reason: 'unparsed listing row: $kimiRow');
        io.sendLine('/model $number');
        await waitForIt(
          () =>
              cli.agent.state.model.provider == 'kimi' &&
              cli.agent.state.model.id == 'kimi-for-coding',
        );
        io.sendLine('/exit');
        await run;

        expect(cli.agent.state.model.baseUrl, 'https://api.kimi.com/coding/v1');
      },
    );

    test('picker pick (provider|model key) moves the whole triple', () async {
      final (cli, _) = await incidentCli(
        kimiEnvKey: 'kimi-key',
        modelsFetcher: (baseUrl, {required apiKey}) async =>
            baseUrl.contains('kimi')
            ? const ['kimi-for-coding', 'k3-256k']
            : const ['gemini-4-argon'],
      );
      final run = await boot(cli);

      await cli.tuiSelectModelForTest('kimi|kimi-for-coding');
      await waitForIt(
        () =>
            cli.agent.state.model.provider == 'kimi' &&
            cli.agent.state.model.id == 'kimi-for-coding',
      );
      io.sendLine('/exit');
      await run;

      expect(cli.agent.state.model.baseUrl, 'https://api.kimi.com/coding/v1');
    });

    test(
      'a same-provider pick keeps the current triple (no provider hop)',
      () async {
        final (cli, _) = await incidentCli(
          kimiEnvKey: 'kimi-key',
          modelsFetcher: (baseUrl, {required apiKey}) async =>
              baseUrl.contains('kimi')
              ? const ['kimi-for-coding']
              : const ['gemini-4-argon', 'gpt-5-copilot'],
        );
        final run = await boot(cli);

        io.sendLine('/model copilot-acme/gpt-5-copilot');
        await waitForIt(() => cli.agent.state.model.id == 'gpt-5-copilot');
        io.sendLine('/exit');
        await run;

        expect(cli.agent.state.model.provider, 'copilot');
        expect(
          cli.agent.state.model.baseUrl,
          'https://api.enterprise.githubcopilot.com',
        );
      },
    );
  });

  group('IT-1/E1: provider removed after listing refuses', () {
    test('a cross-provider pick of an unresolvable provider refuses and '
        'applies no partial triple', () async {
      final (cli, _) = await incidentCli(
        kimiEnvKey: 'kimi-key',
        modelsFetcher: (baseUrl, {required apiKey}) async =>
            baseUrl.contains('kimi')
            ? const ['kimi-for-coding']
            : const ['gemini-4-argon'],
      );
      final run = await boot(cli);

      // E1 is a LISTING-vs-pick race: the row arrives as a STRUCTURED
      // (provider, model) pair whose provider no longer resolves. A TYPED
      // unknown prefix stays a coherent same-provider pasthrough (an
      // OpenRouter-style vendor id) — covered by the UT-1 parser tests.
      await cli.tuiSelectModelForTest('gone-provider|kimi-for-coding');
      await io.out.waitUntilContains('model coherence refusal');
      io.sendLine('/exit');
      await run;

      expect(io.out.toString(), contains('gone-provider'));
      // No partial triple: the active model is untouched.
      expect(cli.agent.state.model.id, 'gemini-4-argon');
      expect(cli.agent.state.model.provider, 'copilot');
    });
  });

  group('IT-1/E3: cross-provider pick with no target key refuses up front', () {
    test(
      'the refusal names the TARGET key slot; no request is built',
      () async {
        // A saved kimi entry whose key slot has no value: listed, pickable,
        // but the switch would bake an empty key — refused up front.
        final store = FakeSecureKeyStore()
          ..map['FA_KEY_COPILOT_ACME'] = 'copilot-key';
        final cache = SecureKeyCache(store);
        final registry = CustomProviderRegistry([
          CustomProviderEntry(
            name: 'copilot-acme',
            apiType: 'copilot',
            baseUrl: 'https://api.enterprise.githubcopilot.com',
            keyName: 'FA_KEY_COPILOT_ACME',
            modelId: 'gemini-4-argon',
          ),
          CustomProviderEntry(
            name: 'kimi-act',
            apiType: 'openai',
            baseUrl: 'https://api.kimi.com/coding/v1',
            keyName: 'FA_KEY_KIMI_ACT',
            modelId: 'kimi-for-coding',
          ),
        ]);
        final fake = FakeStreamFunction([textTurn('ok-1'), textTurn('ok-2')]);
        final cli = AgentCli(
          config: AgentCliConfig(
            model: const Model(
              id: 'gemini-4-argon',
              api: 'openai-completions',
              provider: 'copilot',
              baseUrl: 'https://api.enterprise.githubcopilot.com',
              contextWindow: 1000000,
              maxTokens: 32768,
            ),
            apiKey: 'copilot-key',
            env: env,
            sessionRoot: '/sessions',
            envVarValue: (name) => store.map[name],
            envVarIsSet: (name) => store.map.containsKey(name),
            secureKeys: cache,
            customProviders: registry,
            providerKind: 'copilot',
          ),
          io: io,
          streamFunction: fake.call,
        );
        final run = await boot(cli);

        io.sendLine('/model kimi-act/kimi-for-coding');
        await io.out.waitUntilContains('model coherence refusal');
        io.sendLine('/exit');
        await run;

        final output = io.out.toString();
        expect(output, contains('/key set FA_KEY_KIMI_ACT'));
        expect(output, contains('kimi-act'));
        // The switch never happened — no partial triple, no keyless wiring.
        expect(cli.agent.state.model.provider, 'copilot');
        expect(fake.calls, 0);
      },
    );
  });

  group('IT-2/REG-2: the request-build gate refuses before any socket', () {
    test('a forced mixed active model surfaces the refusal and issues ZERO '
        'requests (AC2, AC4)', () async {
      // The G2 guard wraps the catalog stream factory, so this test rides
      // catalogStreamOverride instead of an injected streamFunction.
      final store = FakeSecureKeyStore()..map['KIMI_API_KEY'] = 'kimi-key';
      final cache = SecureKeyCache(store);
      final fake = FakeStreamFunction([textTurn('should-never-run')]);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: const Model(
            id: 'kimi-for-coding',
            api: 'openai-completions',
            provider: 'copilot',
            baseUrl: 'https://api.enterprise.githubcopilot.com',
            contextWindow: 1000000,
            maxTokens: 32768,
          ),
          // The incident's mixed boot wiring: copilot kind + a kimi key.
          apiKey: 'kimi-key',
          env: env,
          sessionRoot: '/sessions',
          envVarValue: (name) => store.map[name],
          envVarIsSet: (name) => store.map.containsKey(name),
          secureKeys: cache,
          providerKind: 'copilot',
          catalogStreamOverride: (kind, key) => fake.call,
        ),
        io: io,
      );
      final run = await boot(cli);

      io.sendLine('hello');
      await waitForIt(() => !cli.isBusy);
      io.sendLine('/exit');
      await run;

      expect(fake.calls, 0, reason: 'no request may leave the process');
      expect(io.out.toString(), contains('model coherence refusal'));
      expect(io.out.toString(), contains('/provider copilot'));
    });

    test('a coherent model streams through the same wrapper (no false '
        'refusal)', () async {
      final store = FakeSecureKeyStore()..map['KIMI_API_KEY'] = 'kimi-key';
      final cache = SecureKeyCache(store);
      final fake = FakeStreamFunction([textTurn('streams-fine')]);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: const Model(
            id: 'kimi-for-coding',
            api: 'openai-completions',
            provider: 'kimi',
            baseUrl: 'https://api.kimi.com/coding/v1',
            contextWindow: 200000,
            maxTokens: 16384,
          ),
          apiKey: 'kimi-key',
          env: env,
          sessionRoot: '/sessions',
          envVarValue: (name) => store.map[name],
          envVarIsSet: (name) => store.map.containsKey(name),
          secureKeys: cache,
          providerKind: 'openai-completions',
          catalogStreamOverride: (kind, key) => fake.call,
        ),
        io: io,
      );
      final run = await boot(cli);

      io.sendLine('hello');
      await waitForIt(() => !cli.isBusy && fake.calls == 1);
      io.sendLine('/exit');
      await run;

      expect(fake.calls, 1);
      expect(io.out.toString(), contains('streams-fine'));
      expect(io.out.toString(), isNot(contains('model coherence refusal')));
    });
  });

  group('IT-4/REG-2: the 2026-10-22 incident replay fails closed (AC4)', () {
    test(
      'mixed boot + picker pick of kimi-for-coding + message never '
      'produces a copilot-endpoint request carrying kimi-for-coding',
      () async {
        final (cli, fake) = await incidentCli(
          kimiEnvKey: 'kimi-key',
          rideCatalogStream: true,
          modelsFetcher: (baseUrl, {required apiKey}) async =>
              baseUrl.contains('kimi')
              ? const ['kimi-for-coding', 'k3-256k']
              : const ['gemini-4-argon'],
        );
        final run = await boot(cli);

        // The incident's pick, via the picker's cross-provider key.
        await cli.tuiSelectModelForTest('kimi|kimi-for-coding');
        await waitForIt(() => cli.agent.state.model.id == 'kimi-for-coding');

        // REG-3 (AC5): status line, transcript record and the live model
        // agree on the provider after the switch.
        expect(cli.statusProviderLabelForTest(), 'kimi');
        final sessionFile = await _lastModelChangeProvider(env);
        expect(sessionFile, 'kimi');

        io.sendLine('are you coherent?');
        await waitForIt(() => !cli.isBusy && fake.calls == 1);
        io.sendLine('/exit');
        await run;

        // The wire carried the kimi quadruple — never a copilot-endpoint
        // request with a kimi model id.
        expect(fake.models.single.provider, 'kimi');
        expect(fake.models.single.baseUrl, 'https://api.kimi.com/coding/v1');
        expect(fake.models.single.id, 'kimi-for-coding');
      },
    );
  });

  group('rework: review-thread coverage (gh-1788 rework)', () {
    // Thread PRRT_kwDOTXdlLc6vbU_u (BLOCKING): the G2 refusal ErrorEvent
    // must be TERMINAL — the finalized snapshot claims `StopReason.error`
    // (the pushStreamErrorEvent house contract), so the empty-completion
    // classifier verdicts abortedOrError and the one-shot "continue"
    // nudge never fires a second refusal cycle.
    test('a refused turn records stopReason error and fires no '
        'continuation nudge', () async {
      final store = FakeSecureKeyStore()..map['KIMI_API_KEY'] = 'kimi-key';
      final cache = SecureKeyCache(store);
      final fake = FakeStreamFunction([textTurn('should-never-run')]);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: const Model(
            id: 'kimi-for-coding',
            api: 'openai-completions',
            provider: 'copilot',
            baseUrl: 'https://api.enterprise.githubcopilot.com',
            contextWindow: 1000000,
            maxTokens: 32768,
          ),
          apiKey: 'kimi-key',
          env: env,
          sessionRoot: '/sessions',
          envVarValue: (name) => store.map[name],
          envVarIsSet: (name) => store.map.containsKey(name),
          secureKeys: cache,
          providerKind: 'copilot',
          catalogStreamOverride: (kind, key) => fake.call,
        ),
        io: io,
      );
      final run = await boot(cli);

      io.sendLine('hello');
      await waitForIt(() => !cli.isBusy);
      io.sendLine('/exit');
      await run;

      expect(fake.calls, 0, reason: 'no request may leave the process');
      final output = io.out.toString();
      expect(output, contains('model coherence refusal'));
      final messages = cli.agent.state.messages;
      final last = messages.last;
      expect(last, isA<AssistantMessage>());
      final refusalMessage = last as AssistantMessage;
      expect(
        refusalMessage.stopReason,
        StopReason.error,
        reason:
            'a coherence refusal is a terminal error stop, never a '
            'clean empty completion',
      );
      expect(refusalMessage.errorMessage, isNotNull);
      expect(
        messages.whereType<UserMessage>().map((m) => m.content),
        isNot(contains(emptyContinuationNudge)),
        reason: 'the auto-continue nudge must not ride a refused turn',
      );
    });

    // Thread PRRT_kwDOTXdlLc6vbVCd (IMPORTANT): the backstop re-parses
    // with a narrower predicate than the router — a pick the router
    // resolved SAME-provider (active-identity head + a nested
    // vendor-prefixed id the cache does not list) must switch, not be
    // re-refused.
    test('a nested vendor-prefixed id behind the ACTIVE identity head '
        'switches instead of being re-refused by the backstop', () async {
      final (cli, _) = await incidentCli(
        kimiEnvKey: 'kimi-key',
        modelsFetcher: (baseUrl, {required apiKey}) async =>
            baseUrl.contains('kimi')
            ? const ['kimi-for-coding', 'k3-256k']
            : const ['gemini-4-argon'],
      );
      final run = await boot(cli);

      io.sendLine('/model copilot-acme/openai/gpt-4o');
      await waitForIt(
        () =>
            io.out.toString().contains('switched model to') ||
            io.out.toString().contains('model coherence refusal'),
      );
      io.sendLine('/exit');
      await run;

      // The router's rule 1 verdict (head == active identity) stands: a
      // same-provider pick of the full vendor-prefixed id.
      expect(io.out.toString(), contains('switched model to openai/gpt-4o'));
      expect(io.out.toString(), isNot(contains('model coherence refusal')));
      expect(cli.agent.state.model.id, 'openai/gpt-4o');
      expect(cli.agent.state.model.provider, 'copilot');
      expect(
        cli.agent.state.model.baseUrl,
        'https://api.enterprise.githubcopilot.com',
      );
    });

    // Thread PRRT_kwDOTXdlLc6vbVEo (2): the `_switchModel` backstop
    // refusal, driven DIRECTLY (a raw cross-provider shape, no router
    // resolution) — the last-resort guard pins the invariant.
    test('the backstop refuses a forced cross-provider shape and leaves '
        'the state untouched', () async {
      final (cli, fake) = await incidentCli(
        kimiEnvKey: 'kimi-key',
        modelsFetcher: (baseUrl, {required apiKey}) async =>
            baseUrl.contains('kimi')
            ? const ['kimi-for-coding', 'k3-256k']
            : const ['gemini-4-argon'],
      );
      final run = await boot(cli);

      await cli.switchModelUnresolvedForTest('kimi/kimi-for-coding');
      await io.out.waitUntilContains('model coherence refusal');
      io.sendLine('/exit');
      await run;

      expect(
        io.out.toString(),
        contains('"/model" reuse cannot carry a cross-provider pick'),
      );
      expect(io.out.toString(), contains('/provider'));
      // Nothing moved: the triple, the wiring, no request.
      expect(cli.agent.state.model.id, 'gemini-4-argon');
      expect(cli.agent.state.model.provider, 'copilot');
      expect(fake.calls, 0);
    });

    // Thread PRRT_kwDOTXdlLc6vbVEo (1): the WIRED G3 note branch — a
    // re-apply restore whose persisted triple fails the binding
    // validation keeps the boot-coherent model with the loud note.
    test('a persisted triple that fails the binding boots on the launch '
        'model with the loud G3 note and unchanged wiring', () async {
      Future<AgentCli> factory(FakeCliIO cliIo, String sessionName) async {
        final cli = AgentCli(
          config: AgentCliConfig(
            model: Model(
              id: 'start-model',
              api: 'test-api',
              provider: 'test-provider',
              baseUrl: 'https://example.test',
              contextWindow: 100000,
              maxTokens: 4096,
            ),
            apiKey: '',
            env: env,
            sessionRoot: '/sessions',
            sessionName: sessionName,
          ),
          io: cliIo,
          streamFunction: fakeTextTurn,
        );
        return cli;
      }

      // Seed the session the second boot will resume.
      final seedIo = FakeCliIO();
      final first = await factory(seedIo, 'g3-note');
      final run1 = first.run();
      seedIo.sendLine('hi');
      await waitForIt(() => !first.isBusy && seedIo.out.toString().isNotEmpty);
      seedIo.sendLine('/exit');
      await run1;
      await seedIo.close();

      // A triple that BUILDS (buildCliDefaultModel resolves anthropic and
      // builds any id) but FAILS the validating binding constructor: a
      // gpt id on the family-exclusive anthropic endpoint.
      await saveFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
        providerKind: 'anthropic',
        modelId: 'gpt-4o',
        baseUrl: null,
      );

      final g3Io = FakeCliIO();
      final second = await factory(g3Io, 'g3-note');
      final streamBefore = second.agent.streamFunction;
      final run2 = second.run();
      await g3Io.out.waitUntilContains('persisted model');
      g3Io.sendLine('/exit');
      await run2;
      await g3Io.close();

      final out = g3Io.out.toString();
      // The loud note names the conflicted fields and the repair.
      expect(out, contains('model coherence refusal'));
      expect(
        out,
        contains(
          'persisted model "gpt-4o" does not form a valid binding with '
          'provider "anthropic"',
        ),
      );
      expect(out, contains('/provider'));
      // The kept model is the boot-coherent one (OQ3 repair semantics).
      expect(out, contains('keeping start-model'));
      expect(out, isNot(contains('restored gpt-4o')));
      // The boot model and the wiring are untouched.
      expect(second.agent.state.model.id, 'start-model');
      expect(second.agent.state.model.provider, 'test-provider');
      expect(second.agent.state.model.baseUrl, 'https://example.test');
      expect(identical(second.agent.streamFunction, streamBefore), isTrue);
    });
  });

  // The CRAP ratchet CI red (gh-1788 validation): `_foreignFamilyHoldsKey`
  // measured CC-9 at 30.8% coverage — the saved-entry (custom registry)
  // half of the scan had no test reaching it. These drive the three
  // saved-family verdicts end to end: holds the wiring key → refusal,
  // holds a different key → no false refusal, keyless slot → never
  // judged.
  group(
    'rework: the saved-family key check (G2 conservative arm, gh-1788)',
    () {
      /// The mixed-boot fixture with SAVED entries instead of an env-keyed
      /// catalog provider: the copilot entry is active, and a kimi saved
      /// entry exists whose key slot [kimiKey] may or may not hold the key
      /// the session wiring carries.
      Future<(AgentCli, FakeStreamFunction)> savedFamilyCli({
        String? kimiKey,
        String? kimiKeyName = 'FA_KEY_KIMI_ACT',
      }) async {
        final store = FakeSecureKeyStore()
          ..map['FA_KEY_COPILOT_ACME'] = 'copilot-key';
        if (kimiKey != null && kimiKeyName != null) {
          store.map[kimiKeyName] = kimiKey;
        }
        final cache = SecureKeyCache(store);
        await cache.preload(store.map.keys.toList());
        final registry = CustomProviderRegistry([
          CustomProviderEntry(
            name: 'copilot-acme',
            apiType: 'copilot',
            baseUrl: 'https://api.enterprise.githubcopilot.com',
            keyName: 'FA_KEY_COPILOT_ACME',
            modelId: 'gemini-4-argon',
          ),
          CustomProviderEntry(
            name: 'kimi-act',
            apiType: 'openai',
            baseUrl: 'https://api.kimi.com/coding/v1',
            keyName: kimiKeyName,
            modelId: 'kimi-for-coding',
          ),
        ]);
        final fake = FakeStreamFunction([textTurn('streams-through')]);
        final cli = AgentCli(
          config: AgentCliConfig(
            model: const Model(
              id: 'kimi-for-coding',
              api: 'openai-completions',
              provider: 'copilot',
              baseUrl: 'https://api.enterprise.githubcopilot.com',
              contextWindow: 1000000,
              maxTokens: 32768,
            ),
            // The incident's mixed boot wiring: copilot kind + a kimi key.
            apiKey: 'kimi-key',
            env: env,
            sessionRoot: '/sessions',
            envVarValue: (name) => store.map[name],
            envVarIsSet: (name) => store.map.containsKey(name),
            secureKeys: cache,
            customProviders: registry,
            activeCustomName: 'copilot-acme',
            providerKind: 'copilot',
            catalogStreamOverride: (kind, key) => fake.call,
          ),
          io: io,
        );
        return (cli, fake);
      }

      test('a saved foreign family whose key slot holds the WIRING key '
          'refuses the request', () async {
        final (cli, fake) = await savedFamilyCli(kimiKey: 'kimi-key');
        final run = await boot(cli);

        io.sendLine('hello');
        await waitForIt(() => !cli.isBusy);
        io.sendLine('/exit');
        await run;

        expect(fake.calls, 0, reason: 'no request may leave the process');
        final output = io.out.toString();
        expect(output, contains('model coherence refusal'));
        expect(output, contains('DIFFERENT provider family'));
        // No partial anything: the boot triple is untouched.
        expect(cli.agent.state.model.provider, 'copilot');
        expect(cli.agent.state.model.id, 'kimi-for-coding');
      });

      test('a saved foreign family holding a DIFFERENT key never refuses '
          '(the conservative arm)', () async {
        final (cli, fake) = await savedFamilyCli(kimiKey: 'other-key');
        final run = await boot(cli);

        io.sendLine('hello');
        await waitForIt(() => !cli.isBusy && fake.calls == 1);
        io.sendLine('/exit');
        await run;

        expect(fake.calls, 1);
        expect(io.out.toString(), contains('streams-through'));
        expect(io.out.toString(), isNot(contains('model coherence refusal')));
      });

      test(
        'a KEYLESS saved entry is never judged (no slot, no verdict)',
        () async {
          final (cli, fake) = await savedFamilyCli(
            kimiKey: null,
            kimiKeyName: null,
          );
          final run = await boot(cli);

          io.sendLine('hello');
          await waitForIt(() => !cli.isBusy && fake.calls == 1);
          io.sendLine('/exit');
          await run;

          expect(fake.calls, 1);
          expect(io.out.toString(), contains('streams-through'));
          expect(io.out.toString(), isNot(contains('model coherence refusal')));
        },
      );
    },
  );

  // IT-1 (gh-2493): the env-only OpenRouter probe shapes. Every
  // originally refused configuration shares one post-boot state: the
  // legacy-alias model (`provider: openai` from `_legacyOpenAiSpec`'s
  // non-null-baseUrl rule) targeting OpenRouter's DEFAULT endpoint, with
  // the session key resolved from that endpoint's own catalog env names.
  // The G2 gate must count that key as the endpoint's ACTIVE binding and
  // let the request through exactly once; the custom-env control (the
  // probe's passing shape) keeps streaming. The six probe spellings
  // (default binding, explicit `--provider openai-completions`, ±
  // `--session`, the `OPENAI_API_KEY` alias, `FA_PROVIDER_TYPE` +
  // `FA_PROVIDER_CONFIG`) collapse to these distinct states at the G2
  // gate — each case names the probe configuration it reproduces.
  group('IT-1: env-only OpenRouter bindings reach the inner stream (gh-2493 '
      'AC1/AC2)', () {
    const openrouterUrl = 'https://openrouter.ai/api/v1';
    const probeModelId = 'z-ai/glm-4.6';
    // Synthetic sentinels — never real credentials (REG-2).
    const openrouterSentinel = 'gh2493-openrouter-sentinel';
    const openaiAliasSentinel = 'gh2493-openai-alias-sentinel';
    const probeOwnSentinel = 'gh2493-probe-own-sentinel';

    /// The clean-runner boot: no user/project config, an EMPTY secure
    /// store, the session key riding catalog env names only. The model
    /// is built by the production constructor (`buildCliDefaultModel`)
    /// so the test observes the boot's own provider identity, never a
    /// hand-built stand-in.
    Future<(AgentCli, FakeStreamFunction)> probeCli({
      String? baseUrl,
      Map<String, String> envKeys = const {},
      required String sessionKey,
    }) async {
      final store = FakeSecureKeyStore();
      final cache = SecureKeyCache(store);
      final fake = FakeStreamFunction([textTurn('probe-ok')]);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: buildCliDefaultModel(
            'openai-completions',
            modelId: probeModelId,
            baseUrl: baseUrl,
          ),
          // The boot resolves the session key the same way the gate's
          // families will read it — env first, store never (empty).
          apiKey: sessionKey,
          env: env,
          sessionRoot: '/sessions',
          envVarValue: (name) => envKeys[name],
          envVarIsSet: (name) => envKeys.containsKey(name),
          secureKeys: cache,
          providerKind: 'openai-completions',
          catalogStreamOverride: (kind, key) => fake.call,
        ),
        io: io,
      );
      return (cli, fake);
    }

    Future<void> expectStreams((AgentCli, FakeStreamFunction) fixture) async {
      final (cli, fake) = fixture;
      final run = await boot(cli);
      io.sendLine('hello');
      await waitForIt(() => !cli.isBusy);
      io.sendLine('/exit');
      await run;
      final output = io.out.toString();
      expect(
        output,
        isNot(contains('model coherence refusal')),
        reason: 'the env-only binding was refused — CLI output: $output',
      );
      expect(
        fake.calls,
        1,
        reason:
            'the declared binding must reach the inner stream '
            'exactly once',
      );
      // REG-2 inline: the sentinel key values never leak into CLI
      // output.
      expect(output, isNot(contains('sentinel')));
    }

    test('the default OpenRouter binding (default binding, explicit '
        '--provider openai-completions, ± session — the URL the binding '
        'declares) streams', () async {
      // The legacy-alias provenance: the boot really does build
      // `provider: openai` over the OpenRouter default URL (the
      // non-goal-pinned `_legacyOpenAiSpec` rule — the guard must
      // tolerate it, the selection must not change).
      final model = buildCliDefaultModel(
        'openai-completions',
        modelId: probeModelId,
        baseUrl: openrouterUrl,
      );
      expect(
        model.provider,
        'openai',
        reason:
            'the legacy alias is the root-cause provenance; '
            'changing provider auto-selection is a non-goal',
      );
      await expectStreams(
        await probeCli(
          baseUrl: openrouterUrl,
          envKeys: {'OPENROUTER_API_KEY': openrouterSentinel},
          sessionKey: openrouterSentinel,
        ),
      );
    });

    test('the OPENAI_API_KEY alias (the documented fallback name) '
        'streams', () async {
      await expectStreams(
        await probeCli(
          baseUrl: openrouterUrl,
          envKeys: {'OPENAI_API_KEY': openaiAliasSentinel},
          sessionKey: openaiAliasSentinel,
        ),
      );
    });

    test('FA_PROVIDER_TYPE + FA_PROVIDER_CONFIG with '
        'apiKeyEnvVar=OPENROUTER_API_KEY streams (the JSON-controlled '
        'refused pair)', () async {
      // The preconfig boots kind `openai-completions`, the declared
      // baseUrl, and `apiKey = env[apiKeyEnvVar]` — the same post-boot
      // state the JSON probe produced.
      await expectStreams(
        await probeCli(
          baseUrl: openrouterUrl,
          envKeys: {'OPENROUTER_API_KEY': openrouterSentinel},
          sessionKey: openrouterSentinel,
        ),
      );
    });

    test('the custom-env control (apiKeyEnvVar=PROBE_OR_KEY, catalog '
        'key envs unset) streams — renaming the key must stay '
        'unnecessary, not required', () async {
      await expectStreams(
        await probeCli(
          baseUrl: openrouterUrl,
          envKeys: {'PROBE_OR_KEY': probeOwnSentinel},
          sessionKey: probeOwnSentinel,
        ),
      );
    });
  });

  // IT-3 (gh-2493 AC5): a genuine refusal on the HEADLESS surface names
  // only remedies `fa -p` can apply — the FA_PROVIDER_* declaration for
  // a key mismatch, the CLI flags for an identity/binding mismatch — and
  // never a slash command (the probe's `fa: unknown provider: openai`
  // came from the old text suggesting a CLI-invalid alias).
  group('IT-3: the headless refusal repair is surface-valid (gh-2493)', () {
    test('a forced foreign-key refusal in a headless run names the '
        'FA_PROVIDER_* declaration and issues ZERO requests', () async {
      final store = FakeSecureKeyStore()..map['KIMI_API_KEY'] = 'kimi-key';
      final cache = SecureKeyCache(store);
      final fake = FakeStreamFunction([textTurn('should-never-run')]);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: const Model(
            id: 'kimi-for-coding',
            api: 'openai-completions',
            provider: 'copilot',
            baseUrl: 'https://api.enterprise.githubcopilot.com',
            contextWindow: 1000000,
            maxTokens: 32768,
          ),
          // The incident's mixed boot wiring: copilot kind + a kimi key.
          apiKey: 'kimi-key',
          env: env,
          sessionRoot: '/sessions',
          envVarValue: (name) => store.map[name],
          envVarIsSet: (name) => store.map.containsKey(name),
          secureKeys: cache,
          providerKind: 'copilot',
          catalogStreamOverride: (kind, key) => fake.call,
        ),
        io: io,
      );
      await cli.runHeadless('hello');

      expect(fake.calls, 0, reason: 'no request may leave the process');
      final output = io.out.toString();
      expect(output, contains('model coherence refusal'));
      expect(output, contains('FA_PROVIDER_TYPE=copilot'));
      expect(output, contains('FA_PROVIDER_CONFIG'));
      expect(output, contains('"model":"kimi-for-coding"'));
      expect(output, isNot(contains('/provider')), reason: output);
      expect(output, isNot(contains('/model')), reason: output);
      expect(output, isNot(contains('/key')), reason: output);
      // REG-2: the key value never leaks into the headless output.
      expect(output, isNot(contains('kimi-key')));
    });

    test(
      'a genuine foreign key over the OpenRouter default endpoint in a '
      'headless run names the endpoint key env (E4, zero requests)',
      () async {
        final store = FakeSecureKeyStore()..map['KIMI_API_KEY'] = 'kimi-key';
        final cache = SecureKeyCache(store);
        final fake = FakeStreamFunction([textTurn('should-never-run')]);
        final cli = AgentCli(
          config: AgentCliConfig(
            // The gh-2493 legacy-alias triple with a GENUINELY foreign key:
            // the endpoint's own family resolves nothing (no
            // OPENROUTER_API_KEY), the kimi family holds the wiring key —
            // refused, with the remedy naming the key env the endpoint
            // actually wants.
            model: buildCliDefaultModel(
              'openai-completions',
              modelId: 'z-ai/glm-4.6',
              baseUrl: 'https://openrouter.ai/api/v1',
            ),
            apiKey: 'kimi-key',
            env: env,
            sessionRoot: '/sessions',
            envVarValue: (name) => store.map[name],
            envVarIsSet: (name) => store.map.containsKey(name),
            secureKeys: cache,
            providerKind: 'openai-completions',
            catalogStreamOverride: (kind, key) => fake.call,
          ),
          io: io,
        );
        await cli.runHeadless('hello');

        expect(fake.calls, 0, reason: 'no request may leave the process');
        final output = io.out.toString();
        expect(output, contains('model coherence refusal'));
        expect(output, contains('DIFFERENT provider family'));
        expect(output, contains('OPENROUTER_API_KEY'));
        expect(output, contains('FA_PROVIDER_TYPE=openai-completions'));
        expect(output, isNot(contains('/provider')), reason: output);
        expect(output, isNot(contains('/model')), reason: output);
        expect(output, isNot(contains('kimi-key')), reason: output);
      },
    );

    test('an unresolvable model identity in a headless run names CLI '
        'flags with a --provider spelling the CLI accepts', () async {
      final fake = FakeStreamFunction([textTurn('should-never-run')]);
      final cli = AgentCli(
        config: AgentCliConfig(
          // An identity no catalog record resolves (a stale/foreign
          // provider id) — the flags remedy must spell the KIND the CLI
          // accepts, never the dead alias.
          model: const Model(
            id: 'z-ai/glm-4.6',
            api: 'openai-completions',
            provider: 'openai-legacy-unknown',
            baseUrl: 'https://openrouter.ai/api/v1',
            contextWindow: 200000,
            maxTokens: 16384,
          ),
          apiKey: 'or-key',
          env: env,
          sessionRoot: '/sessions',
          secureKeys: SecureKeyCache(FakeSecureKeyStore()),
          providerKind: 'openai-completions',
          catalogStreamOverride: (kind, key) => fake.call,
        ),
        io: io,
      );
      await cli.runHeadless('hello');

      expect(fake.calls, 0, reason: 'no request may leave the process');
      final output = io.out.toString();
      expect(output, contains('--provider openai-completions'));
      expect(output, contains('--model z-ai/glm-4.6'));
      expect(output, contains('--base-url https://openrouter.ai/api/v1'));
      expect(
        output,
        isNot(contains('--provider openai-legacy-unknown')),
        reason: output,
      );
      expect(output, isNot(contains('/provider')), reason: output);
      expect(output, isNot(contains('/model')), reason: output);
    });
  });

  // IT-2 (gh-2493 AC3/AC4): the endpoint-aware ACTIVE verdict must never
  // weaken foreign detection — a catalog env key stays bound to its own
  // default endpoint, and the bypass classes keep their verdicts.
  group('IT-2: the endpoint-aware verdict preserves refusal edges '
      '(gh-2493)', () {
    /// The G2 gate over one explicit quadruple, riding the real stream
    /// wrapper (`catalogStreamOverride`) with the given model and wiring.
    Future<(AgentCli, FakeStreamFunction)> gateCli({
      required Model model,
      required String apiKey,
      required String providerKind,
      Map<String, String> envKeys = const {},
      Map<String, String> storeKeys = const {},
    }) async {
      final store = FakeSecureKeyStore()..map.addAll(storeKeys);
      final cache = SecureKeyCache(store);
      final fake = FakeStreamFunction([textTurn('gate-ok')]);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: model,
          apiKey: apiKey,
          env: env,
          sessionRoot: '/sessions',
          envVarValue: (name) => envKeys[name],
          envVarIsSet: (name) => envKeys.containsKey(name),
          secureKeys: cache,
          providerKind: providerKind,
          catalogStreamOverride: (kind, key) => fake.call,
        ),
        io: io,
      );
      return (cli, fake);
    }

    test('an OPENROUTER_API_KEY env key cannot ride an unrelated CUSTOM '
        'endpoint (non-hijack, zero requests)', () async {
      final (cli, fake) = await gateCli(
        model: const Model(
          id: 'some-model',
          api: 'openai-completions',
          provider: 'openai',
          baseUrl: 'https://api.acme.example/v1',
          contextWindow: 200000,
          maxTokens: 16384,
        ),
        apiKey: 'or-key',
        providerKind: 'openai-completions',
        envKeys: {'OPENROUTER_API_KEY': 'or-key'},
      );
      final run = await boot(cli);
      io.sendLine('hello');
      await waitForIt(() => !cli.isBusy);
      io.sendLine('/exit');
      await run;

      expect(fake.calls, 0, reason: 'no request may leave the process');
      expect(io.out.toString(), contains('DIFFERENT provider family'));
    });

    test('the one-trailing-slash twin of the default endpoint resolves '
        'the env key ACTIVE (the shared normalization)', () async {
      final (cli, fake) = await gateCli(
        model: buildCliDefaultModel(
          'openai-completions',
          modelId: 'z-ai/glm-4.6',
          baseUrl: 'https://openrouter.ai/api/v1/',
        ),
        apiKey: 'or-key',
        providerKind: 'openai-completions',
        envKeys: {'OPENROUTER_API_KEY': 'or-key'},
      );
      final run = await boot(cli);
      io.sendLine('hello');
      await waitForIt(() => !cli.isBusy && fake.calls == 1);
      io.sendLine('/exit');
      await run;

      expect(fake.calls, 1);
      expect(io.out.toString(), isNot(contains('model coherence refusal')));
    });

    test('an explicit session token keeps bypassing the key verdict '
        '(a foreign-family key rides when the user provided it)', () async {
      final (cli, fake) = await gateCli(
        model: const Model(
          id: 'kimi-for-coding',
          api: 'openai-completions',
          provider: 'copilot',
          baseUrl: 'https://api.enterprise.githubcopilot.com',
          contextWindow: 1000000,
          maxTokens: 32768,
        ),
        apiKey: 'kimi-key',
        providerKind: 'copilot',
        envKeys: {'KIMI_API_KEY': 'kimi-key'},
      );
      // `/provider … --token` marks the wiring's key explicitly provided
      // — trusted, never judged (the pre-existing bypass contract).
      cli.explicitToken = true;
      final run = await boot(cli);
      io.sendLine('hello');
      await waitForIt(() => !cli.isBusy && fake.calls == 1);
      io.sendLine('/exit');
      await run;

      expect(fake.calls, 1);
      expect(io.out.toString(), isNot(contains('model coherence refusal')));
    });

    test('header-auth wiring keeps bypassing the key verdict', () async {
      final (cli, fake) = await gateCli(
        model: const Model(
          id: 'kimi-for-coding',
          api: 'openai-completions',
          provider: 'copilot',
          baseUrl: 'https://api.enterprise.githubcopilot.com',
          contextWindow: 1000000,
          maxTokens: 32768,
          headers: {'cookie': 'session-cookie'},
        ),
        apiKey: 'kimi-key',
        providerKind: 'copilot',
        envKeys: {'KIMI_API_KEY': 'kimi-key'},
      );
      final run = await boot(cli);
      io.sendLine('hello');
      await waitForIt(() => !cli.isBusy && fake.calls == 1);
      io.sendLine('/exit');
      await run;

      expect(fake.calls, 1);
      expect(io.out.toString(), isNot(contains('model coherence refusal')));
    });
  });
}

/// A one-turn fake stream serving a single text completion (the G3 fixture
/// shares the shape of the restore-suite helper).
StreamFunction get fakeTextTurn => (model, context, {cancelToken}) {
  final stream = AssistantMessageEventStream();
  stream.push(
    DoneEvent(
      reason: StopReason.stop,
      message: AssistantMessage(
        content: [TextContent(text: 'ok')],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: DateTime.now(),
      ),
    ),
  );
  stream.end();
  return stream;
};

/// The provider named by the LAST `model_change` record under the session
/// root — the transcript half of the REG-3 agreement.
Future<String?> _lastModelChangeProvider(MemoryExecutionEnv env) async {
  String? provider;
  Future<void> walk(String dir) async {
    final listing = await env.listDir(dir);
    for (final info in listing.valueOrNull ?? const <FileInfo>[]) {
      final path = '$dir/${info.name}';
      if (info.kind == FileKind.directory) {
        await walk(path);
      } else if (info.name.endsWith('.jsonl')) {
        final text = (await env.readTextFile(path)).valueOrNull;
        for (final line in (text ?? '').split('\n')) {
          if (!line.contains('"model_change"')) continue;
          try {
            final record = jsonDecode(line) as Map<String, dynamic>;
            provider = record['provider'] as String?;
          } on FormatException {
            // skip torn line
          }
        }
      }
    }
  }

  await walk('/sessions');
  return provider;
}
