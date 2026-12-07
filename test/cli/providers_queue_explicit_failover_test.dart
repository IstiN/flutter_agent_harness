// gh-2661 (AC2/AC7): an explicitly selected queue entry is a chain
// TERMINATOR in the failover stream. A picker- or yaml-marked
// `selection: explicit` entry that dies (401/500/502/...) must fail the
// selection visibly — a later legacy entry is NEVER silently served in
// its place (the kimi_ira wrong-provider fallback this card forbids).
//
// Pinned here at the runtime/stream level:
//   UT-1 — an explicit head dying once does NOT advance onto the legacy
//          sibling; the death surfaces verbatim; the sibling ledger
//          stays zero.
//   UT-2 — the SAME death WITHOUT the explicit marker keeps gh-1781's
//          failover semantics (the sibling serves) — the gate fires for
//          explicit entries only.
//   UT-3 — across calls: the explicit entry's cooldown does NOT move the
//          serving identity onto the sibling; every call retries the
//          selection and fails visibly.
//   UT-4 — a legacy head's failover may still LAND on an explicit entry
//          (serving the selection is the point).
//   UT-5 — the sticky cursor does not advance past an explicit entry on
//          a mid-answer death (queueState.current index stays put).
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

const _zaiUrl = 'https://zai-explicit.test/api/paas/v4';
const _kimiUrl = 'https://kimi-sibling.test/coding/v1';

AssistantMessage _msg(Model model) => AssistantMessage(
  content: const [],
  api: model.api,
  provider: model.provider,
  model: model.id,
  usage: Usage.zero,
  stopReason: StopReason.stop,
  timestamp: DateTime.utc(2026),
);

ProviderQueueEntry _entry(
  String provider,
  String model,
  String baseUrl,
  String keyEnv, {
  bool selectionExplicit = false,
}) => ProviderQueueEntry(
  providerType: provider,
  model: model,
  baseUrl: baseUrl,
  apiKeyEnv: keyEnv,
  selectionExplicit: selectionExplicit,
);

/// A factory where the entry behind key [dyingKey] dies ONCE with a 502,
/// then serves; every other key serves immediately. [served] is the
/// per-key request ledger.
StreamFunction Function(String kind, String apiKey) _factory({
  required String dyingKey,
  required Map<String, int> served,
  bool dieAlways = false,
}) => (kind, apiKey) => (model, context, {cancelToken}) {
  final stream = AssistantMessageEventStream();
  if (apiKey == dyingKey && (dieAlways || (served[apiKey] ?? 0) == 0)) {
    served[apiKey] = (served[apiKey] ?? 0) + 1;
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
  required Map<String, String> secrets,
  required StreamFunction Function(String kind, String apiKey) factory,
}) => ProviderQueueRuntime.build(
  ProviderQueueResolution(
    scope: ProviderQueueScope.env,
    entries: entries,
    notices: const [],
  ),
  secrets: secrets,
  policy: const ModelRolesRetryPolicy(retriesPerEntry: 0),
  streamFactory: factory,
);

Future<List<AssistantMessageEvent>> _turn(ProviderQueueRuntime runtime) =>
    runtime.streamFunction
        .call(runtime.streamFunction.currentModel, const Context(messages: []))
        .toList();

void main() {
  test('UT-1: an explicit head dying never serves the legacy sibling '
      '(gh-2661 AC2/AC7 — zero wrong-provider requests)', () async {
    final served = <String, int>{};
    final runtime = _runtime(
      [
        _entry(
          'zai',
          'glm-4',
          _zaiUrl,
          'FA_KEY_ZAI_X',
          selectionExplicit: true,
        ),
        _entry(
          'openai-completions',
          'kimi-2',
          _kimiUrl,
          'FA_KEY_KIMI_X',),
      ],
      secrets: const {'FA_KEY_ZAI_X': 'zai-key', 'FA_KEY_KIMI_X': 'kimi-key'},
      factory: _factory(dyingKey: 'zai-key', served: served),
    );

    final events = await _turn(runtime);

    // The 502 surfaces verbatim — the selection FAILED visibly.
    final errors = events.whereType<ErrorEvent>().toList();
    expect(errors, hasLength(1));
    expect(errors.single.error.errorMessage, contains('502'));
    // The legacy sibling was NEVER contacted: its ledger stays empty.
    expect(served['zai-key'], 1);
    expect(served.containsKey('kimi-key'), isFalse,
        reason: 'the unselected sibling must record ZERO requests');
  });

  test('UT-2: the same death WITHOUT the explicit marker keeps the '
      'gh-1781 failover semantics (the sibling serves)', () async {
    final served = <String, int>{};
    final runtime = _runtime(
      [
        _entry('zai', 'glm-4', _zaiUrl, 'FA_KEY_ZAI_X'),
        _entry(
          'openai-completions',
          'kimi-2',
          _kimiUrl,
          'FA_KEY_KIMI_X',),
      ],
      secrets: const {'FA_KEY_ZAI_X': 'zai-key', 'FA_KEY_KIMI_X': 'kimi-key'},
      factory: _factory(dyingKey: 'zai-key', served: served),
    );

    final events = await _turn(runtime);

    // Legacy queue: the death advances onto the sibling, the turn lands.
    expect(events.whereType<DoneEvent>(), hasLength(1));
    expect(served['zai-key'], 1);
    expect(served['kimi-key'], 1);
  });

  test('UT-3: across calls the cooling explicit entry is retried and '
      'fails visibly — the sibling never answers', () async {
    final served = <String, int>{};
    final runtime = _runtime(
      [
        _entry(
          'zai',
          'glm-4',
          _zaiUrl,
          'FA_KEY_ZAI_X',
          selectionExplicit: true,
        ),
        _entry(
          'openai-completions',
          'kimi-2',
          _kimiUrl,
          'FA_KEY_KIMI_X',),
      ],
      secrets: const {'FA_KEY_ZAI_X': 'zai-key', 'FA_KEY_KIMI_X': 'kimi-key'},
      // The selection endpoint is DOWN (dies every time).
      factory: _factory(
        dyingKey: 'zai-key',
        served: served,
        dieAlways: true,
      ),
    );

    await _turn(runtime);
    await _turn(runtime);

    // Both calls hit the selection; the sibling never served.
    expect(served['zai-key'], greaterThanOrEqualTo(2));
    expect(served.containsKey('kimi-key'), isFalse);
    // The serving identity never drifted: the display model stays the
    // explicit entry's model across calls.
    expect(runtime.streamFunction.currentModel.id, 'glm-4');
  });

  test('UT-4: the explicit selection takes the serving position at start '
      '— a preceding legacy head never answers for it', () async {
    final served = <String, int>{};
    final runtime = _runtime(
      [
        _entry('zai', 'glm-4', _zaiUrl, 'FA_KEY_ZAI_X'),
        _entry(
          'openai-completions',
          'kimi-2',
          _kimiUrl,
          'FA_KEY_KIMI_X',
          selectionExplicit: true,
        ),
      ],
      secrets: const {'FA_KEY_ZAI_X': 'zai-key', 'FA_KEY_KIMI_X': 'kimi-key'},
      factory: _factory(dyingKey: 'zai-key', served: served),
    );

    final events = await _turn(runtime);

    // The user's pick is the serving identity from the FIRST request:
    // the explicit entry starts and serves; the legacy head is never
    // contacted (it must not ride ahead of the selection).
    expect(events.whereType<DoneEvent>(), hasLength(1));
    expect(served['kimi-key'], 1);
    expect(served.containsKey('zai-key'), isFalse);
    expect(runtime.streamFunction.currentModel.id, 'kimi-2');
  });

  test('UT-5: a mid-answer explicit death does not advance the sticky '
      'cursor onto the sibling', () async {
    final served = <String, int>{};
    final runtime = _runtime(
      [
        _entry(
          'zai',
          'glm-4',
          _zaiUrl,
          'FA_KEY_ZAI_X',
          selectionExplicit: true,
        ),
        _entry(
          'openai-completions',
          'kimi-2',
          _kimiUrl,
          'FA_KEY_KIMI_X',),
      ],
      secrets: const {'FA_KEY_ZAI_X': 'zai-key', 'FA_KEY_KIMI_X': 'kimi-key'},
      factory: _factory(
        dyingKey: 'zai-key',
        served: served,
        dieAlways: true,
      ),
    );

    await _turn(runtime);

    // The queue health's current index still names the SELECTION (0) —
    // the cursor never silently moved onto the sibling.
    expect(runtime.state.currentIndex, 0);
  });
}
