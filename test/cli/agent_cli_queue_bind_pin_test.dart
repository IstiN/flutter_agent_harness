// gh-2598: a FA_PROVIDERS_QUEUE entry's explicit `contextWindow` is THE
// window — applied at binding, in every run mode, independent of HTTP.
// The gh-2584 fix guarded the DETECTION path only: a fresh model cache
// (no /models round-trip) or a no-report endpoint skipped the pin
// entirely (the gh-2588 leg booted at the 200k catalog default while the
// entry pinned 700000), and no boot line ever told the operator a pin
// was live. These tests pin the bind-time contract:
//
// AC1 — fresh cache: the boot line says `(queue entry pin)`, the model
//       and the shared registry carry the pin, no HTTP happens.
// AC2 — no-report endpoint: the pin stands and the note says the
//       endpoint reported nothing (never «carried default»).
// AC3 — differing report: the divergence note prints once, the registry
//       keeps the pin.
// AC4 — the compaction planner derives from the pin (registry → wiring).
// AC5 — failover onto a pinned entry republishes THAT entry's pin; the
//       previous entry's pin is not reused.
// AC6 — no pin anywhere: today's carried-default / detection behavior.
// AC7 — `/model-edit contextWindow` wins over the pin and says so.
// E1/E3/E4/E5 — the edge shapes (maxTokens-only, same-id pins, reload,
// unknown model id).
library;

import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

const _keyEnv = 'FA_KEY_ZAI';
const _baseUrl = 'https://zai.test/api/coding/paas/v4';

AssistantMessage _msg(Model model) => AssistantMessage(
  content: const [],
  api: model.api,
  provider: model.provider,
  model: model.id,
  usage: Usage.zero,
  stopReason: StopReason.stop,
  timestamp: DateTime.utc(2026),
);

StreamFunction Function(String kind, String apiKey) _servingFactory() =>
    (kind, apiKey) => (model, context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      final full = _msg(model);
      stream
        ..push(StartEvent(partial: _msg(model)))
        ..push(DoneEvent(reason: StopReason.stop, message: full))
        ..end();
      return stream;
    };

/// A factory where the entry behind key [dyingKey] dies ONCE with a 502
/// (the agent_cli_queue_model_resync_test.dart failover shape), then
/// serves; every other entry serves immediately.
StreamFunction Function(String kind, String apiKey) _failoverFactory({
  required String dyingKey,
  required Map<String, int> served,
}) =>
    (kind, apiKey) => (model, context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      if (apiKey == dyingKey && (served[apiKey] ?? 0) == 0) {
        served[apiKey] = 1;
        stream
          ..push(
            ErrorEvent(
              reason: StopReason.error,
              error: AssistantMessage(
                content: const [],
                api: model.api,
                provider: model.provider,
                model: model.id,
                usage: Usage.zero,
                stopReason: StopReason.error,
                errorMessage: '502 Bad Gateway',
                timestamp: DateTime.utc(2026),
              ),
            ),
          )
          ..end();
        return stream;
      }
      served[apiKey] = (served[apiKey] ?? 0) + 1;
      final full = _msg(model);
      stream
        ..push(StartEvent(partial: _msg(model)))
        ..push(DoneEvent(reason: StopReason.stop, message: full))
        ..end();
      return stream;
    };

ProviderQueueRuntime _runtime(
  List<ProviderQueueEntry> entries, {
  Map<String, String> secrets = const {_keyEnv: 'zai-key'},
  StreamFunction Function(String kind, String apiKey)? streamFactory,
}) => ProviderQueueRuntime.build(
  ProviderQueueResolution(
    scope: ProviderQueueScope.env,
    entries: entries,
    notices: const [],
  ),
  secrets: secrets,
  policy: const ModelRolesRetryPolicy(retriesPerEntry: 0),
  streamFactory: streamFactory ?? _servingFactory(),
);

/// A `/models` mock reporting the given per-id windows/caps (the plain
/// OpenAI `{"data": …}` shape). Ids WITHOUT an entry answer with no
/// limit fields at all (the no-report shape).
MockClient _modelsClient({required Map<String, (int, int)> limits}) =>
    MockClient((request) async {
      if (request.url.path.endsWith('/models')) {
        final data = [
          for (final entry in limits.entries)
            {
              'id': entry.key,
              'context_window': entry.value.$1,
              'max_output_tokens': entry.value.$2,
            },
        ];
        return http.Response(jsonEncode({'data': data}), 200);
      }
      return http.Response('not found', 404);
    });

/// A `/models` mock answering 200 with ids but NO limit fields (AC2).
MockClient _modelsClientNoLimits({required List<String> ids}) =>
    MockClient((request) async {
      if (request.url.path.endsWith('/models')) {
        return http.Response(
          jsonEncode({
            'data': [
              for (final id in ids) {'id': id},
            ],
          }),
          200,
        );
      }
      return http.Response('not found', 404);
    });

AgentCli _queueCli(
  FakeCliIO io,
  ProviderQueueRuntime runtime, {
  http.Client? modelsClient,
  Map<String, String>? providerQueueEnv,
  required MemoryExecutionEnv env,
}) => AgentCli(
  config: AgentCliConfig(
    model: testModel,
    apiKey: '[REDACTED:Sensitive-Value]',
    env: env,
    sessionRoot: '/sessions',
    providersQueueRuntime: runtime,
    modelsHttpClient: modelsClient,
    providerQueueEnv: providerQueueEnv,
  ),
  io: io,
  streamFunction: FakeStreamFunction([textTurn('ok')]).call,
);

/// Waits until the boot's model-cache refresh has settled.
Future<void> _refreshSettled(AgentCli cli, FakeCliIO io, {String? reason}) =>
    waitForIt(
      () => io.out.toString().isNotEmpty && cli.modelCacheFuture == null,
      reason: reason ?? 'boot model refresh settled',
    );

ProviderQueueEntry _entry(
  String model, {
  int? contextWindow,
  int? maxTokens,
  String apiKeyEnv = _keyEnv,
}) => ProviderQueueEntry(
  providerType: 'zai',
  model: model,
  baseUrl: _baseUrl,
  apiKeyEnv: apiKeyEnv,
  contextWindow: contextWindow,
  maxTokens: maxTokens,
);

void main() {
  late FakeCliIO io;
  late MemoryExecutionEnv env;

  setUp(() {
    io = FakeCliIO();
    env = MemoryExecutionEnv(cwd: '/work');
  });

  tearDown(() => io.close());

  group('AC1 — bind-time authority with a fresh model cache', () {
    test('boot line says (queue entry pin); model + registry carry the '
        'pin; no /models round-trip happens', () async {
      var modelsRequests = 0;
      final modelsClient = MockClient((request) async {
        modelsRequests++;
        return http.Response(jsonEncode({'data': []}), 200);
      });
      final runtime = _runtime([
        _entry('glm-5.3-flash', contextWindow: 700000),
      ]);
      final cli = _queueCli(io, runtime, env: env, modelsClient: modelsClient);
      // A disk-backed cache younger than 24h: the live /models
      // round-trip is skipped (the gh-2588 leg's exact shape).
      cli.modelCacheFresh.add(cli.agent.state.model.provider);

      // The bind-time line prints at construction, before any refresh.
      expect(cli.agent.state.model.contextWindow, 700000);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        700000,
      );
      expect(
        io.out.toString(),
        contains('model context window: 700000 (queue entry pin)'),
      );

      final run = cli.run();
      await _refreshSettled(cli, io);
      io.sendLine('/exit');
      await run;

      expect(cli.agent.state.model.contextWindow, 700000);
      expect(modelsRequests, 0, reason: 'fresh cache skips the round-trip');
      expect(io.out.toString(), isNot(contains('carried default')));
    });

    test('E5 — an entry model absent from the catalog still publishes '
        '(the registry is keyed by id, not catalog membership)', () async {
      final runtime = _runtime([
        _entry('totally-unknown-glm', contextWindow: 700000),
      ]);
      final cli = _queueCli(io, runtime, env: env);
      expect(cli.agent.state.model.id, 'totally-unknown-glm');
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        700000,
      );
    });
  });

  group('AC2 — a no-report endpoint never mints a carried default', () {
    test('the pin stands and the note says the endpoint reported '
        'nothing', () async {
      final runtime = _runtime([
        _entry('glm-5.3-flash', contextWindow: 700000),
      ]);
      final cli = _queueCli(
        io,
        runtime,
        env: env,
        modelsClient: _modelsClientNoLimits(ids: const ['glm-5.3-flash']),
      );
      final run = cli.run();
      await _refreshSettled(cli, io, reason: 'no-report refresh settled');
      io.sendLine('/exit');
      await run;

      expect(cli.agent.state.model.contextWindow, 700000);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        700000,
      );
      final out = io.out.toString();
      // The endpoint's silence is stated — with the pin, never a
      // carried default.
      expect(out, contains('queue entry pin'));
      expect(out, contains('reported nothing'));
      expect(out, isNot(contains('carried default')));
      expect(out, isNot(contains('not reported by the endpoint')));
    });

    test('AC6 — the same no-report endpoint on an UNPINNED entry keeps '
        "today's carried-default note", () async {
      final runtime = _runtime([_entry('glm-no-pin')]);
      final cli = _queueCli(
        io,
        runtime,
        env: env,
        modelsClient: _modelsClientNoLimits(ids: const ['glm-no-pin']),
      );
      final run = cli.run();
      await _refreshSettled(cli, io, reason: 'unpinned refresh settled');
      io.sendLine('/exit');
      await run;

      final out = io.out.toString();
      expect(out, contains('not reported by the endpoint'));
      expect(out, contains('carried default'));
      expect(out, isNot(contains('queue entry pin')));
    });
  });

  group('AC3 — a differing report notes the divergence once', () {
    test('divergence note printed once; the registry keeps the pin', () async {
      final runtime = _runtime([
        _entry('glm-5.3-flash', contextWindow: 700000),
      ]);
      final cli = _queueCli(
        io,
        runtime,
        env: env,
        modelsClient: _modelsClient(
          limits: const {'glm-5.3-flash': (128000, 16384)},
        ),
      );
      final run = cli.run();
      await io.out.waitUntilContains(
        'endpoint reported 128000',
        reason: 'divergence note printed',
      );
      await _refreshSettled(cli, io);
      io.sendLine('/exit');
      await run;

      final out = io.out.toString();
      expect('queue entry pin'.allMatches(out).length, greaterThanOrEqualTo(1));
      expect('endpoint reported 128000'.allMatches(out).length, 1);
      expect(cli.agent.state.model.contextWindow, 700000);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        700000,
      );
      expect(
        cli
            .contextWindowRegistry
            .entries[ModelWindowKey.of(cli.agent.state.model)]
            ?.source,
        ContextWindowSource.userPin,
      );
    });
  });

  group('AC4 — the compaction planner derives from the pin', () {
    for (final pin in const [700000, 131072]) {
      test('window $pin flows registry → model → compaction wiring', () async {
        final runtime = _runtime([_entry('glm-5.3-flash', contextWindow: pin)]);
        final cli = _queueCli(io, runtime, env: env);
        final model = cli.agent.state.model;
        expect(model.contextWindow, pin);
        expect(cli.contextWindowRegistry.windowFor(model), pin);

        final wiring = resolveCompactionHostWiring(
          mainModel: model,
          contextWindowCap: cli.config.contextWindowCap,
        );
        expect(wiring.window, pin);
        expect(wiring.conversationWindow, pin);
        final scaled = CompactionSettings.forWindow(pin);
        expect(wiring.settings.reserveTokens, scaled.reserveTokens);
        expect(wiring.settings.keepRecentTokens, scaled.keepRecentTokens);
        // Monotone: thresholds scale with the pin, never inverted.
        expect(wiring.settings.reserveTokens, lessThan(wiring.window));
        expect(wiring.settings.keepRecentTokens, lessThan(wiring.window));
      });
    }
  });

  group('AC5 — failover republishes the NEW entry’s pin', () {
    test('entry 2 has its own pin (no-report endpoint): the registry '
        'row moves to entry 2’s pin; entry 1’s is not reused', () async {
      final served = <String, int>{};
      final runtime = _runtime(
        [
          ProviderQueueEntry(
            providerType: 'anthropic',
            model: 'queue-a',
            apiKeyEnv: 'K_A',
            baseUrl: 'https://a.test/v1',
            contextWindow: 700000,
          ),
          ProviderQueueEntry(
            providerType: 'anthropic',
            model: 'queue-b',
            apiKeyEnv: 'K_B',
            baseUrl: 'https://b.test/v1',
            contextWindow: 800000,
          ),
        ],
        secrets: const {'K_A': 'a', 'K_B': 'b'},
        streamFactory: _failoverFactory(dyingKey: 'a', served: served),
      );
      final cli = _queueCli(io, runtime, env: env);
      expect(cli.agent.state.model.id, 'queue-a');
      expect(cli.agent.state.model.contextWindow, 700000);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        700000,
      );

      final run = cli.run();
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      await waitForIt(
        () async => (await repo.list(cwd: '/work')).isNotEmpty,
        reason: 'session persisted',
      );
      io.sendLine('start');
      await waitForIt(() => !cli.isBusy, reason: 'run completed');
      io.sendLine('/exit');
      await run;

      // The 502 moved the sticky cursor to queue-b; the display model
      // AND the registry row follow entry 2's own pin.
      expect(runtime.streamFunction.currentModel.id, 'queue-b');
      expect(cli.agent.state.model.id, 'queue-b');
      expect(cli.agent.state.model.contextWindow, 800000);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        800000,
      );
    });

    test('E3 — two entries share one model id with different pins: the '
        'ACTIVE entry’s pin is live and a failover republishes', () async {
      final served = <String, int>{};
      final runtime = _runtime(
        [
          ProviderQueueEntry(
            providerType: 'anthropic',
            model: 'same-model',
            apiKeyEnv: 'K_A',
            baseUrl: 'https://a.test/v1',
            contextWindow: 700000,
          ),
          ProviderQueueEntry(
            providerType: 'anthropic',
            model: 'same-model',
            apiKeyEnv: 'K_B',
            baseUrl: 'https://b.test/v1',
            contextWindow: 800000,
          ),
        ],
        secrets: const {'K_A': 'a', 'K_B': 'b'},
        streamFactory: _failoverFactory(dyingKey: 'a', served: served),
      );
      final cli = _queueCli(io, runtime, env: env);
      final identity = cli.agent.state.model;
      expect(identity.id, 'same-model');
      expect(identity.contextWindow, 700000);
      expect(cli.contextWindowRegistry.windowFor(identity), 700000);

      final run = cli.run();
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      await waitForIt(
        () async => (await repo.list(cwd: '/work')).isNotEmpty,
        reason: 'session persisted',
      );
      io.sendLine('start');
      await waitForIt(() => !cli.isBusy, reason: 'run completed');
      io.sendLine('/exit');
      await run;

      // Same model identity, now serving entry 2: the row was
      // republished to entry 2's pin (later publish wins).
      expect(cli.agent.state.model.contextWindow, 800000);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        800000,
      );
    });

    test('E3b — a SKIPPED head sharing the model id never lends its pin '
        'to the serving entry', () async {
      // The head has no key in the snapshot → skipped at build; the
      // second entry serves. The cursor indexes the CHAIN (serving
      // entries), so the ACTIVE entry's pin (222) must be the live one.
      final runtime = _runtime([
        _entry('same-model', contextWindow: 111111, apiKeyEnv: 'K_MISSING'),
        _entry('same-model', contextWindow: 222222, apiKeyEnv: _keyEnv),
      ]);
      final cli = _queueCli(io, runtime, env: env);
      expect(cli.agent.state.model.id, 'same-model');
      expect(cli.agent.state.model.contextWindow, 222222);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        222222,
        reason: 'the serving entry’s pin publishes, not the skipped head’s',
      );
    });

    test('E3c — same-id entries WITHOUT an explicit baseUrl: a failover '
        'publishes the NEW entry’s pin (review repro, gh-2598 r2)', () async {
      // The default-endpoint shape the review flagged: entry.baseUrl is
      // null, so the chain-built model rides the catalog default and
      // `entryForModel`'s raw identity match NEVER succeeds — the lookup
      // falls to `entryForModelId`, whose sticky cursor is STILL on the
      // old entry while the failover notice fires (the notice runs
      // inside `_failover`, before the cursor advances). Entry 1's pin
      // must not republish over entry 2's row.
      final served = <String, int>{};
      final runtime = _runtime(
        [
          ProviderQueueEntry(
            providerType: 'zai',
            model: 'same-model',
            apiKeyEnv: 'K_A',
            // NO baseUrl — the zai catalog default endpoint.
            contextWindow: 700000,
          ),
          ProviderQueueEntry(
            providerType: 'zai',
            model: 'same-model',
            apiKeyEnv: 'K_B',
            contextWindow: 800000,
          ),
        ],
        secrets: const {'K_A': 'a', 'K_B': 'b'},
        streamFactory: _failoverFactory(dyingKey: 'a', served: served),
      );
      final cli = _queueCli(io, runtime, env: env);
      final identity = cli.agent.state.model;
      expect(
        identity.baseUrl,
        'https://api.z.ai/api/coding/paas/v4',
        reason: 'the chain-built model rides the catalog default',
      );
      expect(identity.contextWindow, 700000);
      expect(cli.contextWindowRegistry.windowFor(identity), 700000);

      final run = cli.run();
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      await waitForIt(
        () async => (await repo.list(cwd: '/work')).isNotEmpty,
        reason: 'session persisted',
      );
      io.sendLine('start');
      await waitForIt(() => !cli.isBusy, reason: 'run completed');
      io.sendLine('/exit');
      await run;

      // AC5/E3 for the default-endpoint shape: the registry row and the
      // pin line move to entry 2's pin, and entry 1's line printed only
      // ONCE (at wiring — the failover notice republished 800000).
      expect(cli.agent.state.model.contextWindow, 800000);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        800000,
        reason: 'entry 1’s cursor-lagged pin must not win the row',
      );
      final out = io.out.toString();
      expect(out, contains('model context window: 800000 (queue entry pin)'));
      expect(
        'model context window: 700000 (queue entry pin)'.allMatches(out).length,
        1,
        reason: 'the old pin line prints at wiring, never on the failover',
      );
    });

    test('E3d — same id, one endpoint spelled two ways (trailing slash '
        'vs catalog default): the serving entry’s pin wins', () async {
      // Entry 1 names the zai default endpoint WITH a trailing slash;
      // entry 2 rides the default itself. `ModelWindowKey.of` folds the
      // slash (they are the same endpoint — one registry row), so the
      // pin lookup must resolve to the SERVING entry, not to whichever
      // entry's string happens to compare equal first.
      final served = <String, int>{};
      final runtime = _runtime(
        [
          ProviderQueueEntry(
            providerType: 'zai',
            model: 'same-model',
            apiKeyEnv: 'K_A',
            baseUrl: 'https://api.z.ai/api/coding/paas/v4/',
            contextWindow: 700000,
          ),
          ProviderQueueEntry(
            providerType: 'zai',
            model: 'same-model',
            apiKeyEnv: 'K_B',
            // NO baseUrl — the same endpoint without the slash.
            contextWindow: 800000,
          ),
        ],
        secrets: const {'K_A': 'a', 'K_B': 'b'},
        streamFactory: _failoverFactory(dyingKey: 'a', served: served),
      );
      final cli = _queueCli(io, runtime, env: env);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        700000,
      );

      final run = cli.run();
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      await waitForIt(
        () async => (await repo.list(cwd: '/work')).isNotEmpty,
        reason: 'session persisted',
      );
      io.sendLine('start');
      await waitForIt(() => !cli.isBusy, reason: 'run completed');
      io.sendLine('/exit');
      await run;

      expect(cli.agent.state.model.contextWindow, 800000);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        800000,
        reason: 'the shared endpoint row carries the serving entry’s pin',
      );
    });
  });

  group('AC1 — the pin line marks wiring and failovers, not every notice', () {
    test('a same-entry transport retry does NOT reprint the pin line '
        '(the registry republish stays silent)', () async {
      // retriesPerEntry: 1 + an instant sleeper: the 502 produces ONE
      // transportRetry notice, then the same entry serves. The line is
      // the wiring/failover marker (AC1) — a retry notice carries no
      // new pin and must not echo it.
      final served = <String, int>{};
      final runtime = ProviderQueueRuntime.build(
        ProviderQueueResolution(
          scope: ProviderQueueScope.env,
          entries: [_entry('glm-5.3-flash', contextWindow: 700000)],
          notices: const [],
        ),
        secrets: const {_keyEnv: 'zai-key'},
        policy: const ModelRolesRetryPolicy(retriesPerEntry: 1),
        sleeper: (delay, token) async => true,
        streamFactory: _failoverFactory(dyingKey: 'zai-key', served: served),
      );
      final cli = _queueCli(io, runtime, env: env);
      expect(
        'model context window: 700000 (queue entry pin)'
            .allMatches(io.out.toString())
            .length,
        1,
        reason: 'the wiring line printed exactly once',
      );

      final run = cli.run();
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      await waitForIt(
        () async => (await repo.list(cwd: '/work')).isNotEmpty,
        reason: 'session persisted',
      );
      io.sendLine('start');
      await waitForIt(() => !cli.isBusy, reason: 'run completed');
      io.sendLine('/exit');
      await run;

      // The retry notice fired (the same entry served after the 502) but
      // the pin line was NOT echoed; the registry row keeps the pin.
      expect(
        served['zai-key'],
        greaterThanOrEqualTo(2),
        reason: 'the dying key served again after the in-place retry',
      );
      expect(
        'model context window: 700000 (queue entry pin)'
            .allMatches(io.out.toString())
            .length,
        1,
        reason: 'a retry notice is not a pin switch — no echo',
      );
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        700000,
      );
    });
  });

  group('AC7 — /model-edit wins over the pin, loudly', () {});

  group('AC7 — /model-edit wins over the pin, loudly', () {
    test('manual contextWindow overrides the queue pin; the reload '
        'preserves it (E4)', () async {
      final queueJson = jsonEncode([
        {
          'provider_type': 'zai',
          'provider_config': {
            'model': 'glm-5.3-flash',
            'baseUrl': _baseUrl,
            'apiKeyEnv': _keyEnv,
            'contextWindow': 700000,
          },
        },
      ]);
      final runtime = _runtime([
        _entry('glm-5.3-flash', contextWindow: 700000),
      ]);
      final cli = _queueCli(
        io,
        runtime,
        env: env,
        modelsClient: _modelsClient(limits: const {}),
        providerQueueEnv: {'FA_PROVIDERS_QUEUE': queueJson},
      );
      expect(cli.agent.state.model.contextWindow, 700000);

      final run = cli.run();
      await _refreshSettled(cli, io);
      io.sendLine('/model-edit contextWindow 900000');
      await io.out.waitUntilContains(
        'model context window set to 900000',
        reason: 'model-edit applied',
      );
      // The output names the override (the status line tells the truth).
      expect(io.out.toString(), contains('overrides the queue entry pin'));

      // E4: the queue reload path (quota-feed rebind) must not clobber
      // the manual override.
      await cli.attachProviderQueueQuotaFeed();
      expect(cli.agent.state.model.contextWindow, 900000);
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        900000,
      );

      io.sendLine('/exit');
      await run;
    });
  });

  group('E1 — a maxTokens-only entry', () {
    test('the cap publishes; the window keeps the carried-default '
        'behavior; no pin line for the window', () async {
      final runtime = _runtime([_entry('glm-cap-pin', maxTokens: 12345)]);
      final cli = _queueCli(
        io,
        runtime,
        env: env,
        modelsClient: _modelsClientNoLimits(ids: const ['glm-cap-pin']),
      );
      expect(cli.agent.state.model.maxTokens, 12345);
      expect(io.out.toString(), isNot(contains('queue entry pin')));

      final run = cli.run();
      await _refreshSettled(cli, io);
      io.sendLine('/exit');
      await run;

      expect(cli.agent.state.model.maxTokens, 12345);
      expect(io.out.toString(), contains('carried default'));
    });
  });

  group('gh-2614 — the no-pin binding is loud (runner-env regression)', () {
    // The runner env was rewritten between the gh-2588 leg and the
    // 47290434655 leg; the rewrite dropped `"contextWindow":700000` and
    // the leg silently rode the 200k catalog default with NO diagnostic
    // naming the missing pin. The wiring must say so.
    test('an unpinned serving entry names itself and the carried value '
        'at wiring; no pin line, no registry write', () async {
      final runtime = _runtime([_entry('glm-5.3-flash')]);
      final cli = _queueCli(io, runtime, env: env);
      // The zai catalog default — the value the leg actually rode.
      expect(cli.agent.state.model.contextWindow, 200000);
      final out = io.out.toString();
      expect(out, contains('declares no contextWindow'));
      expect(out, contains('zai/glm-5.3-flash'));
      expect(out, contains('200000'));
      expect(out, isNot(contains('queue entry pin')));
      expect(
        cli.contextWindowRegistry.windowFor(cli.agent.state.model),
        isNull,
      );
    });

    test('the real runner env JSON (2 entries, no pins) parsed through '
        'parseProviderQueueEnv serves the catalog default and says so; '
        'the same JSON with the pin restored serves the pin', () async {
      // The EXACT env this bug ticket was filed from (both entries, the
      // media-modality rewrite, no window field anywhere).
      const runnerQueueNoPin =
          '[{"provider_type":"zai","provider_config":{"baseUrl":'
          '"https://api.z.ai/api/coding/paas/v4","model":"glm-5.3-flash",'
          '"apiKeyEnv":"ZAI_CODE_KEY","input":["text","image"]}},'
          '{"provider_type":"openai-completions","provider_config":'
          '{"baseUrl":"https://api.kimi.com/coding/v1","model":'
          '"kimi-for-coding","apiKeyEnv":"KIMI_REVIEW_KEY",'
          '"input":["text","image"]}}]';
      final secrets = const {
        'ZAI_CODE_KEY': 'zai-key',
        'KIMI_REVIEW_KEY': 'kimi-key',
      };
      ProviderQueueRuntime build(String json) {
        final parsed = parseProviderQueueEnv(json);
        return ProviderQueueRuntime.build(
          ProviderQueueResolution(
            scope: ProviderQueueScope.env,
            entries: parsed.entries,
            notices: const [],
          ),
          secrets: secrets,
          policy: const ModelRolesRetryPolicy(retriesPerEntry: 0),
          streamFactory: _servingFactory(),
        );
      }

      // No pin in the env → the zai catalog default serves, loudly named.
      final unpinned = _queueCli(io, build(runnerQueueNoPin), env: env);
      expect(unpinned.agent.state.model.contextWindow, 200000);
      expect(unpinned.agent.state.model.id, 'glm-5.3-flash');
      expect(io.out.toString(), contains('declares no contextWindow'));

      // The SAME env with the pin re-added → 700000 serves + the pin
      // line. Nothing between the env and the serving model drops it.
      final pinnedJson = runnerQueueNoPin.replaceFirst(
        '"apiKeyEnv":"ZAI_CODE_KEY"',
        '"apiKeyEnv":"ZAI_CODE_KEY","contextWindow":700000',
      );
      final pinned = _queueCli(io, build(pinnedJson), env: env);
      expect(pinned.agent.state.model.contextWindow, 700000);
      expect(
        io.out.toString(),
        contains('model context window: 700000 (queue entry pin)'),
      );
    });

    test('the note fires once per entry, and a failover onto another '
        'unpinned entry names THAT entry', () async {
      var served = <String, int>{};
      final runtime = _runtime(
        [
          _entry('glm-first', apiKeyEnv: 'KEY_A'),
          _entry('glm-second', apiKeyEnv: 'KEY_B'),
        ],
        secrets: const {'KEY_A': 'a-key', 'KEY_B': 'b-key'},
        streamFactory: _failoverFactory(dyingKey: 'a-key', served: served),
      );
      final cli = _queueCli(io, runtime, env: env);
      final out = io.out.toString();
      expect('declares no contextWindow'.allMatches(out).length, 1);
      expect(out, contains('zai/glm-first'));

      final run = cli.run();
      io.sendLine('start');
      await io.out.waitUntilContains(
        'zai/glm-second declares no contextWindow',
        reason: 'failover note names the new entry',
      );
      await waitForIt(() => !cli.isBusy, reason: 'run completed');
      io.sendLine('/exit');
      await run;
      expect(
        'declares no contextWindow'.allMatches(io.out.toString()).length,
        2,
        reason: 'one per entry label — the wiring note plus the failover',
      );
    });
  });
}
