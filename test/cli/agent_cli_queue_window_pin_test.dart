// gh-2584: a FA_PROVIDERS_QUEUE entry's explicit `contextWindow`/`maxTokens`
// pins the model's limits exactly like a `roles:` chain entry does — the
// boot-time endpoint detection (`refreshModelCache` →
// `_applyDetectedContextWindow`/`_applyDetectedMaxTokens`) must not
// displace them. A DIFFERING endpoint report logs a divergence note (pin
// stands); an EQUAL report publishes as verification; entries WITHOUT the
// overrides keep today's detection semantics (gh-1742 invariant 2).
//
// The bug measured on the first 700k leg (run 46900485274): the queue
// entry pinned 700000, the zai endpoint reported 200000, and every
// compaction line of the leg read /200000 because `_rolesPinnedLimits`
// consulted only the roles: chain.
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

ProviderQueueRuntime _runtime(List<ProviderQueueEntry> entries) =>
    ProviderQueueRuntime.build(
      ProviderQueueResolution(
        scope: ProviderQueueScope.env,
        entries: entries,
        notices: const [],
      ),
      secrets: const {_keyEnv: 'zai-key'},
      policy: const ModelRolesRetryPolicy(retriesPerEntry: 0),
      streamFactory: _servingFactory(),
    );

/// A `/models` mock reporting the given per-id windows/caps (the plain
/// OpenAI `{"data": …}` shape `parseModelsResponse` reads).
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

AgentCli _queueCli(
  FakeCliIO io,
  ProviderQueueRuntime runtime, {
  http.Client? modelsClient,
}) => AgentCli(
  config: AgentCliConfig(
    model: testModel,
    apiKey: 'zai-key',
    env: MemoryExecutionEnv(cwd: '/work'),
    sessionRoot: '/sessions',
    providersQueueRuntime: runtime,
    modelsHttpClient: modelsClient,
  ),
  io: io,
  streamFunction: FakeStreamFunction([textTurn('ok')]).call,
);

/// Waits until the boot's model-cache refresh has settled (the banner
/// prints before the unawaited refresh kicks off, so output non-empty +
/// a null future is the settled shape).
Future<void> _refreshSettled(AgentCli cli, FakeCliIO io, {String? reason}) =>
    waitForIt(
      () => io.out.toString().isNotEmpty && cli.modelCacheFuture == null,
      reason: reason ?? 'boot model refresh settled',
    );

void main() {
  late FakeCliIO io;
  late MemoryExecutionEnv env;

  setUp(() {
    io = FakeCliIO();
    env = MemoryExecutionEnv(cwd: '/work');
  });

  tearDown(() => io.close());

  AgentCli queueCli(
    ProviderQueueRuntime runtime, {
    http.Client? modelsClient,
  }) => _queueCli(io, runtime, modelsClient: modelsClient);

  test(
    'AC1: an explicit queue contextWindow survives a differing '
    'endpoint report — pin stands, divergence note names both numbers',
    () async {
      final runtime = _runtime([
        ProviderQueueEntry(
          providerType: 'zai',
          model: 'glm-5.3-flash',
          baseUrl: _baseUrl,
          apiKeyEnv: _keyEnv,
          contextWindow: 700000,
        ),
      ]);
      final cli = queueCli(
        runtime,
        modelsClient: _modelsClient(
          limits: const {'glm-5.3-flash': (200000, 16384)},
        ),
      );
      // AC5 shape at wiring: the pin publishes immediately, before any
      // refresh can run.
      final wired = cli.agent.state.model;
      expect(wired.contextWindow, 700000);
      expect(cli.contextWindowRegistry.windowFor(wired), 700000);
      expect(
        cli.contextWindowRegistry.entries[ModelWindowKey.of(wired)]?.source,
        ContextWindowSource.userPin,
      );

      final run = cli.run();
      await waitForIt(
        () => io.out.toString().contains('queue entry pin'),
        reason: 'divergence note printed',
      );
      await _refreshSettled(cli, io);
      io.sendLine('/exit');
      await run;

      expect(cli.agent.state.model.contextWindow, 700000);
      // gh-2598: the boot also carries the bind-time pin line — select
      // the DIVERGENCE note (the only line naming both numbers).
      final note = io.out
          .toString()
          .split('\n')
          .firstWhere((line) => line.contains('endpoint reported'));
      expect(note, contains('700000'));
      expect(note, contains('200000'));
      // The registry keeps the PIN — the endpoint report did not displace it.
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
    },
  );

  test('AC2: a queue entry WITHOUT contextWindow keeps today\'s detection '
      'semantics — the endpoint report applies', () async {
    final runtime = _runtime([
      ProviderQueueEntry(
        providerType: 'zai',
        model: 'glm-no-pin',
        baseUrl: _baseUrl,
        apiKeyEnv: _keyEnv,
      ),
    ]);
    final cli = queueCli(
      runtime,
      modelsClient: _modelsClient(
        limits: const {'glm-no-pin': (111111, 16384)},
      ),
    );
    final run = cli.run();
    await io.out.waitUntilContains(
      'model context window: 111111 (from endpoint)',
      reason: 'endpoint window applied on the unpinned queue model',
    );
    await _refreshSettled(cli, io);
    io.sendLine('/exit');
    await run;

    expect(cli.agent.state.model.contextWindow, 111111);
  });

  test('AC3: an EQUAL endpoint report publishes as verification — no '
      'rebuild, no divergence note', () async {
    final runtime = _runtime([
      ProviderQueueEntry(
        providerType: 'zai',
        model: 'glm-5.3-flash',
        baseUrl: _baseUrl,
        apiKeyEnv: _keyEnv,
        contextWindow: 700000,
        maxTokens: 32768,
      ),
    ]);
    final cli = queueCli(
      runtime,
      modelsClient: _modelsClient(
        limits: const {'glm-5.3-flash': (700000, 32768)},
      ),
    );
    final run = cli.run();
    // The confirming report republishes the registry row as an endpoint
    // verification (source flips userPin → endpointReport) — the
    // deterministic post-refresh signal.
    await waitForIt(
      () =>
          cli
              .contextWindowRegistry
              .entries[ModelWindowKey.of(cli.agent.state.model)]
              ?.source ==
          ContextWindowSource.endpointReport,
      reason: 'equal report published as verification',
    );
    await _refreshSettled(cli, io);
    io.sendLine('/exit');
    await run;

    expect(cli.agent.state.model.contextWindow, 700000);
    expect(cli.agent.state.model.maxTokens, 32768);
    // gh-2598: the BIND line legitimately names the pin at wiring — the
    // contract this test pins is the ABSENCE of a divergence note and of
    // any endpoint-driven rebuild, not the absence of the pin marker.
    expect(io.out.toString(), isNot(contains('endpoint reported')));
    expect(io.out.toString(), isNot(contains('(from endpoint)')));
    expect(io.out.toString(), isNot(contains('endpoint reported nothing')));
    expect(cli.contextWindowRegistry.windowFor(cli.agent.state.model), 700000);
  });

  test('AC4: an explicit queue maxTokens survives a differing endpoint '
      'cap (mixed flags — window still rides detection)', () async {
    final runtime = _runtime([
      ProviderQueueEntry(
        providerType: 'zai',
        model: 'glm-cap-pin',
        baseUrl: _baseUrl,
        apiKeyEnv: _keyEnv,
        maxTokens: 12345,
      ),
    ]);
    final cli = queueCli(
      runtime,
      modelsClient: _modelsClient(limits: const {'glm-cap-pin': (111111, 999)}),
    );
    final run = cli.run();
    await io.out.waitUntilContains(
      'model context window: 111111 (from endpoint)',
      reason: 'unpinned window rides detection as today',
    );
    await _refreshSettled(cli, io);
    io.sendLine('/exit');
    await run;

    expect(cli.agent.state.model.maxTokens, 12345);
    expect(
      io.out.toString(),
      contains('model max tokens: 12345 (queue entry pin'),
    );
    expect(io.out.toString(), contains('endpoint reported 999'));
    // The pinned cap was NOT replaced.
    expect(io.out.toString(), isNot(contains('model max tokens: 999')));
  });

  test('AC5: the pin publishes at wiring so an endpoint with NO window '
      'report still leaves the pin verified, and the unverified-default '
      'note stays silent', () async {
    final runtime = _runtime([
      ProviderQueueEntry(
        providerType: 'zai',
        model: 'glm-5.3-flash',
        baseUrl: _baseUrl,
        apiKeyEnv: _keyEnv,
        contextWindow: 700000,
      ),
    ]);
    // The endpoint answers /models with NO window data at all.
    final cli = queueCli(
      runtime,
      modelsClient: MockClient((request) async {
        if (request.url.path.endsWith('/models')) {
          return http.Response('{"data":[{"id":"glm-5.3-flash"}]}', 200);
        }
        return http.Response('not found', 404);
      }),
    );
    final run = cli.run();
    await _refreshSettled(cli, io, reason: 'no-report refresh settled');
    io.sendLine('/exit');
    await run;

    expect(cli.agent.state.model.contextWindow, 700000);
    // The pin is verified by construction (a deliberate user override) —
    // children spawned after boot ride it (AC5).
    expect(cli.contextWindowRegistry.windowFor(cli.agent.state.model), 700000);
    expect(cli.contextWindowRegistry.isVerified(cli.agent.state.model), isTrue);
    // The carried value is a pin, not a default — no unverified-default note.
    expect(io.out.toString(), isNot(contains('not reported by the endpoint')));
  });

  test('AC5 failover: a mid-run failover onto a PINNED entry re-publishes '
      'the pin — the registry row rides the notice listener', () async {
    // The 2-entry REG shape, scripted so the head dies once with a 502
    // and the queue fails over onto the pinned second entry (the
    // agent_cli_queue_model_resync_test.dart failover-factory shape —
    // the notice listener under test only fires through a REAL notice).
    final served = <String, int>{};
    final runtime = ProviderQueueRuntime.build(
      ProviderQueueResolution(
        scope: ProviderQueueScope.env,
        entries: [
          ProviderQueueEntry(
            providerType: 'zai',
            model: 'm-plain',
            baseUrl: _baseUrl,
            apiKeyEnv: 'FA_KEY_FO_A',
          ),
          ProviderQueueEntry(
            providerType: 'zai',
            model: 'm-pin',
            baseUrl: _baseUrl,
            apiKeyEnv: 'FA_KEY_FO_B',
            contextWindow: 700000,
          ),
        ],
        notices: const [],
      ),
      secrets: const {'FA_KEY_FO_A': 'fo-a', 'FA_KEY_FO_B': 'fo-b'},
      policy: const ModelRolesRetryPolicy(retriesPerEntry: 0),
      streamFactory: (kind, apiKey) => (model, context, {cancelToken}) {
        final stream = AssistantMessageEventStream();
        if (apiKey == 'fo-a' && (served[apiKey] ?? 0) == 0) {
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
      },
    );
    final cli = AgentCli(
      config: AgentCliConfig(
        model: testModel,
        apiKey: '[REDACTED:Sensitive-Value]',
        env: env,
        sessionRoot: '/sessions',
        providersQueueRuntime: runtime,
      ),
      io: io,
      streamFunction: FakeStreamFunction([textTurn('ok')]).call,
    );
    // Wiring shape: the unpinned head publishes nothing — the registry
    // learns the pin only through the failover-republish leg.
    expect(cli.agent.state.model.id, 'm-plain');
    expect(cli.contextWindowRegistry.windowFor(cli.agent.state.model), isNull);

    final run = cli.run();
    await waitForIt(
      () async => (await JsonlSessionRepo(
        fs: env,
        sessionsRoot: '/sessions',
      ).list(cwd: '/work')).isNotEmpty,
      reason: 'session persisted',
    );
    io.sendLine('start');
    await waitForIt(() => !cli.isBusy, reason: 'failover run completed');
    io.sendLine('/exit');
    await run;

    // The 502 moved the sticky cursor onto the pinned entry; the notice
    // listener re-synced the display model AND re-published its pin.
    expect(runtime.streamFunction.currentModel.id, 'm-pin');
    expect(cli.agent.state.model.id, 'm-pin');
    expect(cli.contextWindowRegistry.windowFor(cli.agent.state.model), 700000);
    expect(
      cli
          .contextWindowRegistry
          .entries[ModelWindowKey.of(cli.agent.state.model)]
          ?.source,
      ContextWindowSource.userPin,
      reason: 'the failover notice re-published the NEW entry\'s pin',
    );
  });

  test('entryForModelId prefers the sticky cursor and falls back to the '
      'first entry naming the id', () {
    final runtime = _runtime([
      ProviderQueueEntry(
        providerType: 'zai',
        model: 'm-plain',
        baseUrl: _baseUrl,
        apiKeyEnv: _keyEnv,
      ),
      ProviderQueueEntry(
        providerType: 'zai',
        model: 'm-pin',
        baseUrl: _baseUrl,
        apiKeyEnv: _keyEnv,
        contextWindow: 700000,
      ),
    ]);
    // Cursor at the head (boot shape): the head entry answers.
    expect(runtime.entryForModelId('m-plain')?.model, 'm-plain');
    expect(runtime.entryForModelId('m-pin')?.model, 'm-pin');
    // Cursor moved to entry 1: it answers for its own id; the id no
    // cursor entry serves falls back to the FIRST entry naming it.
    runtime.state.recordCurrentIndex(1);
    expect(runtime.entryForModelId('m-pin')?.model, 'm-pin');
    expect(runtime.entryForModelId('m-plain')?.model, 'm-plain');
    // No entry names the id → null (an off-queue /model switch).
    expect(runtime.entryForModelId('other'), isNull);
  });

  test('REG: a pin on ANOTHER queue entry never shields the active '
      'unpinned model', () async {
    final runtime = _runtime([
      ProviderQueueEntry(
        providerType: 'zai',
        model: 'm-plain',
        baseUrl: _baseUrl,
        apiKeyEnv: _keyEnv,
      ),
      ProviderQueueEntry(
        providerType: 'zai',
        model: 'm-pin',
        baseUrl: _baseUrl,
        apiKeyEnv: _keyEnv,
        contextWindow: 700000,
      ),
    ]);
    final cli = queueCli(
      runtime,
      modelsClient: _modelsClient(
        limits: const {'m-plain': (111111, 16384), 'm-pin': (200000, 16384)},
      ),
    );
    final run = cli.run();
    await io.out.waitUntilContains(
      'model context window: 111111 (from endpoint)',
      reason: 'the active unpinned head still rides detection',
    );
    await _refreshSettled(cli, io);
    io.sendLine('/exit');
    await run;

    expect(cli.agent.state.model.id, 'm-plain');
    expect(cli.agent.state.model.contextWindow, 111111);
  });
}
