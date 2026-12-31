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

  test('blocked: the second interactive opener stands down before the '
      'resume cap — zero provider calls, zero transcript bytes', () async {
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
    expect(
      _capRan(out()),
      isFalse,
      reason: 'the pre-claim boot cap never ran for a viewer',
    );
    expect(
      (await env.readTextFile(path)).valueOrNull,
      before,
      reason: 'the viewer wrote zero transcript bytes',
    );

    io.sendLine('/exit');
    await run;
  }, timeout: const Timeout.factor(4));

  test('free: the first opener claims first, then caps once', () async {
    final path = await seedOverWindow('two-phase-target');
    final before = (await env.readTextFile(path)).valueOrNull;
    final (:cli, calls: calls) = countingCli('two-phase-target');

    final run = cli.run();
    for (
      var i = 0;
      i < 5000 &&
          !((await env.readTextFile(
                store.sidecarPath(path),
              )).valueOrNull?.contains('"pid":4242') ??
              false);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    // The claim landed (we own the sidecar) and the owner cap ran after
    // it: its receipt is visible, with zero provider calls (the
    // trigger..window regime defers the durable compaction).
    expect(
      _capRan(out()),
      isTrue,
      reason: 'the owner boot cap ran after the claim',
    );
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
    expect(
      _capRan(out()),
      isFalse,
      reason: 'the headless blocked run never caps',
    );
    expect(
      (await env.readTextFile(path)).valueOrNull,
      before,
      reason: 'the blocked run wrote zero transcript bytes',
    );
  }, timeout: const Timeout.factor(4));

  /// A previous run's stale job entry (pid-less = nothing to verify →
  /// the boot reconcile drops it and rewrites the manifest). The file is
  /// the pre-claim owner-effect observable for the review round: a
  /// viewer/blocked open must leave the shared `running.json` untouched
  /// — taking the file over is owner work.
  Future<String> seedStaleJobManifest() async {
    const manifestPath = '/work/.fah/bash_jobs/running.json';
    await env.writeFile(
      manifestPath,
      '[{"id":"stale-previous-run","command":"prev-run-job","pid":null}]',
    );
    return manifestPath;
  }

  test(
    'blocked: a viewer runs zero owner-side boot work — no plugin-ready '
    'hooks, no job-manifest reconcile (review: AC1 ordering letter)',
    () async {
      final path = await seedOverWindow('two-phase-target');
      await seedLiveLease(path);
      final manifestPath = await seedStaleJobManifest();
      final (:cli, calls: calls) = countingCli('two-phase-target');

      var pluginReady = 0;
      cli.pluginSessionReadyListeners.add(() => pluginReady++);

      final run = cli.run();
      for (var i = 0; i < 5000 && !out().contains('ALREADY DRIVEN'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(out(), contains('ALREADY DRIVEN'), reason: 'viewer mode');
      expect(cli.viewer, isNotNull);
      expect(calls, isEmpty);

      // The pre-claim owner effects NEVER ran for the viewer.
      expect(
        pluginReady,
        0,
        reason:
            'plugin session-ready hooks never fire for a session '
            'this process does not drive',
      );
      final manifest = (await env.readTextFile(manifestPath)).valueOrNull;
      expect(
        manifest,
        contains('stale-previous-run'),
        reason:
            'the viewer never reconciles the shared job manifest — '
            'the stale entry stays for the driving owner to reap',
      );

      io.sendLine('/exit');
      await run;
    },
    timeout: const Timeout.factor(4),
  );

  test('headless blocked: exit 3 before any plugin hook or manifest '
      'reconcile (review: AC1 ordering letter)', () async {
    final path = await seedOverWindow('two-phase-target');
    await seedLiveLease(path);
    final manifestPath = await seedStaleJobManifest();
    final (:cli, calls: calls) = countingCli('two-phase-target');

    var pluginReady = 0;
    cli.pluginSessionReadyListeners.add(() => pluginReady++);

    final exit = await cli.runHeadless('wake');

    expect(exit, 3, reason: 'a live owner blocks the headless run');
    expect(
      pluginReady,
      0,
      reason: 'the blocked run fires no plugin session-ready hooks',
    );
    expect(
      (await env.readTextFile(manifestPath)).valueOrNull,
      contains('stale-previous-run'),
      reason: 'the blocked run never takes the shared job manifest over',
    );
    expect(calls, isEmpty);
  }, timeout: const Timeout.factor(4));

  test(
    'free: the owner boot still fires the plugin hook and reaps the '
    'stale entry — after the claim (review: the reorder loses nothing)',
    () async {
      final path = await seedOverWindow('two-phase-target');
      final manifestPath = await seedStaleJobManifest();
      final (:cli, calls: calls) = countingCli('two-phase-target');

      var pluginReady = 0;
      cli.pluginSessionReadyListeners.add(() => pluginReady++);

      final run = cli.run();
      for (
        var i = 0;
        i < 5000 &&
            !((await env.readTextFile(
                  store.sidecarPath(path),
                )).valueOrNull?.contains('"pid":4242') ??
                false);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(_capRan(out()), isTrue, reason: 'the owner boot cap ran');
      expect(
        pluginReady,
        1,
        reason: 'the owner boot publishes session readiness exactly once',
      );
      expect(
        (await env.readTextFile(manifestPath)).valueOrNull,
        isNot(contains('stale-previous-run')),
        reason: 'the owner boot reconciles the shared job manifest',
      );

      io.sendLine('/exit');
      await run;
    },
    timeout: const Timeout.factor(4),
  );

  /// A headless-rig CLI whose stream answers EVERY request with one text
  /// turn — the boot cap / pre-flight compaction calls and the prompt
  /// itself all settle (a resumed over-trigger session needs more than
  /// the fixed two-turn fake [countingCli] uses).
  AgentCli answeringHeadlessCli(int pid) {
    final io = FakeCliIO();
    return AgentCli(
      config: AgentCliConfig(
        model: testModelDef(),
        apiKey: '[REDACTED:Sensitive-Value]',
        env: env,
        sessionRoot: '/sessions',
        sessionName: 'headless-release',
        providerKind: 'openai-completions',
        compactionEngine: CompactionEngine.classic,
        skillsAccess: SkillsAccess.granted,
        initialOverheadCalibration: const OverheadCalibration(
          1.0,
          measured: true,
        ),
        leaseStore: store,
        processId: pid,
      ),
      io: io,
      streamFunction: (model, context, {cancelToken}) => FakeStreamFunction([
        textTurn('answer'),
      ]).call(model, context, cancelToken: cancelToken),
    );
  }

  test(
    'headless: a graceful run releases its lease — the immediate '
    '`--session` resume is not blocked (gh-2764 review, CI PTY ACH.3)',
    () async {
      final path = await seedOverWindow('headless-release');
      final firstCli = answeringHeadlessCli(4242);

      final first = await firstCli.runHeadless('wake');
      expect(first, 0, reason: 'the first run drives and settles cleanly');

      // A graceful headless exit must release the lease the interactive
      // teardown releases (#428 "release OUR lease (graceful exit)"): the
      // sidecar is gone right after run 1.
      expect(
        (await env.fileInfo(store.sidecarPath(path))).valueOrNull,
        isNull,
        reason:
            'run 1 released its lease on exit — no stale sidecar left '
            'looking live',
      );

      // The resume run (herdr ACH.3: `fa --session <id>` right after the
      // pane dies) must NOT read a live lease: a blocked acquire here is
      // exit 3, and a wake loop loses every sub-staleAfter resume.
      final secondExit = await answeringHeadlessCli(4243).runHeadless('wake');
      expect(
        secondExit,
        0,
        reason:
            'the immediate resume re-claims the released lease — '
            'never the blocked banner (exit 3)',
      );
    },
    timeout: const Timeout.factor(4),
  );

  /// gh-2889: a folder model state that differs from the launch model so
  /// the resume restore binds and would write a `model_change` record.
  Future<void> seedFolderModelState() => env.writeFile(
    folderModelStatePath(sessionsRoot: '/sessions', cwd: '/work'),
    '{"providerKind":"openai-completions",'
    '"modelId":"folder-model","baseUrl":"https://folder.example.test"}',
  );

  Future<int> modelChangeCount(String path) async {
    final text = (await env.readTextFile(path)).valueOrNull ?? '';
    return '"type":"model_change"'.allMatches(text).length;
  }

  test('gh-2889: a viewer boot appends ZERO session bytes even when the '
      'folder model state restores a different binding (no model_change '
      'record pre-claim)', () async {
    final path = await seedOverWindow('lease-model');
    await seedFolderModelState();
    await seedLiveLease(path);
    final before = (await env.readTextFile(path)).valueOrNull;
    final counted = countingCli('lease-model');
    final cli = counted.cli;
    final calls = counted.calls;

    final run = cli.run();
    await waitForIt(
      () => out().contains('ALREADY DRIVEN'),
      reason: 'the live lease turns this boot into a viewer',
    );
    expect(cli.viewer, isNotNull);
    expect(calls, isEmpty, reason: 'zero provider calls for a viewer');
    expect(
      (await env.readTextFile(path)).valueOrNull,
      before,
      reason:
          'the restore model_change is a session write — a viewer boot '
          'appends zero bytes (gh-2764 AC3)',
    );
    expect(await modelChangeCount(path), 0);

    io.sendLine('/exit');
    await run;
  }, timeout: const Timeout.factor(4));

  test('gh-2889: the owner boot commits the deferred restore model_change '
      'exactly once, after the claim', () async {
    final path = await seedOverWindow('owner-model');
    await seedFolderModelState();
    final cli = countingCli('owner-model').cli;

    final run = cli.run();
    for (
      var i = 0;
      i < 5000 && cli.agent.state.model.id != 'folder-model';
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(cli.viewer, isNull, reason: 'a free session drives');
    expect(cli.agent.state.model.id, 'folder-model');
    await waitForIt(
      () async => await modelChangeCount(path) == 1,
      reason: 'the deferred restore binding lands after the claim',
    );
    final text = (await env.readTextFile(path)).valueOrNull ?? '';
    expect(
      text,
      contains('"modelId":"folder-model"'),
      reason: 'the recorded leaf pin names the restored model',
    );
    expect(await modelChangeCount(path), 1, reason: 'exactly once');

    io.sendLine('/exit');
    await run;
  }, timeout: const Timeout.factor(4));
}
