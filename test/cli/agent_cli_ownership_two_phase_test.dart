import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// gh-2764 IT-5 (AC1): the two-phase open. The ownership claim happens
/// BEFORE any owner effect — most critically before `capResumedContext`,
/// whose summarization pass is a provider call plus compaction records.
/// A second opener of an already-driven session therefore stands down as
/// a viewer (or exits headless 3) with ZERO summarizer calls and ZERO
/// transcript bytes; a first opener of a free session caps normally
/// AFTER its claim.
/// The boot cap's user-visible receipts: the trigger..window regime
/// defers (the `[resume] context over the compaction trigger` line) and
/// the over-window regime trims locally (`trimmed locally to`). Either
/// proves the cap RAN; neither may appear pre-claim.
bool _capRan(String out) =>
    out.contains('context over the compaction trigger') ||
    out.contains('trimmed locally to');

void main() {
  // 131072-token window: trigger 114688 (window - 16384 reserve). The
  // seed (~120k tokens) lands OVER THE TRIGGER, UNDER THE WINDOW — the
  // regime where the boot cap deterministically prints its receipt and
  // defers the durable compaction (LM-free, no write). The receipt is
  // the cap-ran observable the two-phase ordering gates.
  const windowTokens = 131072;

  Model testModelDef() => const Model(
    id: 'test-model',
    api: 'test-api',
    provider: 'test-provider',
    baseUrl: 'https://example.test',
    contextWindow: windowTokens,
    maxTokens: 4096,
  );

  late MemoryExecutionEnv env;
  late FakeCliIO io;
  late JsonlSessionRepo repo;
  late FileSessionLeaseStore store;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work', shell: FakeShell());
    io = FakeCliIO();
    repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    store = FileSessionLeaseStore(env: env);
  });
  tearDown(() => io.close());

  String out() => io.out.toString();

  Future<String> seedOverWindow(String name) async {
    await env.writeFile('/work/.fah/memory/.last_maintenance', '');
    final seed = await repo.create(
      JsonlSessionCreateOptions(cwd: '/work', metadata: {'agent': 'cli'}),
    );
    await seed.appendSessionName(name);
    for (var i = 0; i < 10; i++) {
      await seed.appendMessage(UserMessage.text('old$i ${'a' * 4000}'));
    }
    final firstKept = await seed.appendMessage(
      UserMessage.text('kept0 ${'a' * 4000}'),
    );
    await seed.appendCompaction(
      summary: 'earlier marathon context',
      firstKeptEntryId: firstKept,
      tokensBefore: 99999,
    );
    // 10 old + 1 kept0 + 112 kept ≈ 123 × 4000 chars ≈ 120k estimated
    // tokens: between the 114688 trigger and the 131072 window.
    for (var i = 1; i < 113; i++) {
      await seed.appendMessage(UserMessage.text('kept$i ${'a' * 4000}'));
    }
    final meta = await seed.getMetadata();
    return meta.path;
  }

  Future<void> seedLiveLease(String sessionPath) async {
    final when = DateTime(2026, 9, 15, 14, 32).toUtc();
    await env.writeFile(
      store.sidecarPath(sessionPath),
      '{"host":"cli","sessionId":"other-boot","pid":999,'
      '"bootId":"owner-boot","heartbeatAt":"${when.toIso8601String()}",'
      '"acquiredAt":"${when.toIso8601String()}"}',
    );
  }

  ({AgentCli cli, List<int> calls}) countingCli(String sessionName) {
    final calls = <int>[];
    final inner = FakeStreamFunction([
      textTurn('boot cap summary pass'),
      textTurn('answer'),
    ]);
    final cli = AgentCli(
      config: AgentCliConfig(
        model: testModelDef(),
        apiKey: '[REDACTED:Sensitive-Value]',
        env: env,
        sessionRoot: '/sessions',
        sessionName: sessionName,
        providerKind: 'openai-completions',
        compactionEngine: CompactionEngine.classic,
        skillsAccess: SkillsAccess.granted,
        initialOverheadCalibration: const OverheadCalibration(
          1.0,
          measured: true,
        ),
        leaseStore: store,
        processId: 4242,
      ),
      io: io,
      streamFunction: (model, context, {cancelToken}) {
        calls.add(calls.length + 1);
        return inner.call(model, context, cancelToken: cancelToken);
      },
    );
    return (cli: cli, calls: calls);
  }

  test(
    'blocked: the second interactive opener stands down before the '
    'resume cap — zero provider calls, zero transcript bytes',
    () async {
      final path = await seedOverWindow('two-phase-target');
      await seedLiveLease(path);
      final before = (await env.readTextFile(path)).valueOrNull;
      final (:cli, calls: calls) = countingCli('two-phase-target');

      final run = cli.run();
      for (var i = 0; i < 5000 && !out().contains('ALREADY DRIVEN'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(out(), contains('ALREADY DRIVEN'), reason: 'viewer mode');
      expect(cli.viewer, isNotNull);

      // The pre-claim cap NEVER ran: no summarizer request, no compaction
      // write, byte-identical transcript.
      expect(calls, isEmpty, reason: 'zero provider calls pre-claim');
      expect(_capRan(out()), isFalse,
          reason: 'the pre-claim boot cap never ran for a viewer');
      expect(
        (await env.readTextFile(path)).valueOrNull,
        before,
        reason: 'the viewer wrote zero transcript bytes',
      );

      io.sendLine('/exit');
      await run;
    },
    timeout: const Timeout.factor(4),
  );

  test('free: the first opener claims first, then caps once', () async {
    final path = await seedOverWindow('two-phase-target');
    final before = (await env.readTextFile(path)).valueOrNull;
    final (:cli, calls: calls) = countingCli('two-phase-target');

    final run = cli.run();
    for (var i = 0;
        i < 5000 &&
            !((await env.readTextFile(store.sidecarPath(path)))
                    .valueOrNull
                    ?.contains('"pid":4242') ??
                false);
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    // The claim landed (we own the sidecar) and the owner cap ran after
    // it: its receipt is visible, with zero provider calls (the
    // trigger..window regime defers the durable compaction).
    expect(_capRan(out()), isTrue,
        reason: 'the owner boot cap ran after the claim');
    expect(calls, isEmpty, reason: 'the deferred cap regime is LM-free');
    expect(
      (await env.readTextFile(path)).valueOrNull,
      before,
      reason: 'the deferred cap writes nothing (idle open adds no bytes)',
    );

    io.sendLine('/exit');
    await run;
  }, timeout: const Timeout.factor(4));

  test('headless blocked: exit 3 before any cap/provider/write', () async {
    final path = await seedOverWindow('two-phase-target');
    await seedLiveLease(path);
    final before = (await env.readTextFile(path)).valueOrNull;
    final (:cli, calls: calls) = countingCli('two-phase-target');

    final exit = await cli.runHeadless('wake');

    expect(exit, 3, reason: 'a live owner blocks the headless run');
    expect(calls, isEmpty, reason: 'no provider call, no cap pass');
    expect(_capRan(out()), isFalse,
        reason: 'the headless blocked run never caps');
    expect(
      (await env.readTextFile(path)).valueOrNull,
      before,
      reason: 'the blocked run wrote zero transcript bytes',
    );
  }, timeout: const Timeout.factor(4));
}
