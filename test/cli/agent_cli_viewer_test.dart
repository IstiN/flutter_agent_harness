import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// 14:32 local wall-clock: the banner's "since HH:MM" round-trips
/// through toLocal, so this pins the exact banner text in any TZ.
final DateTime _kFixedWhen = DateTime(2026, 9, 15, 14, 32);

/// The compressed inbox tick for cadence-bound rigs: 20ms keeps the
/// every-other-tick lease wiring intact while "waits one tick" walls
/// shrink from seconds to milliseconds. The production default (2s)
/// stays pinned by its own test.
const Duration _kFastTick = Duration(milliseconds: 20);

/// Session ownership from the CLI's side (#428): a live `_owner.json`
/// lease turns a second `fa` into a VIEWER (exact banner, composer →
/// owner's mailbox, zero session-file writes); graceful exit releases;
/// a dead owner's stale lease is re-acquired fresh with a warning;
/// headless runs refuse over a live lease.
void main() {
  late MemoryExecutionEnv env;
  late FakeCliIO io;
  late JsonlSessionRepo repo;
  late FileSessionLeaseStore store;
  late FileMessagingRepository fabric;
  late FileSessionPresenceStore presence;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    io = FakeCliIO();
    repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    store = FileSessionLeaseStore(env: env);
    fabric = FileMessagingRepository(
      env: env,
      root: '/sessions/--work--/messages',
    );
    presence = FileSessionPresenceStore(env: env, root: '/sessions');
  });
  tearDown(() => io.close());

  Future<SessionMetadata> namedSession(String name) async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await session.appendSessionName(name);
    return session.getMetadata();
  }

  Future<void> seedLiveLease(
    String sessionPath, {
    int pid = 999,
    String bootId = 'owner-boot',
    DateTime? acquiredAt,
  }) async {
    final when = (acquiredAt ?? _kFixedWhen).toUtc();
    await env.writeFile(
      store.sidecarPath(sessionPath),
      const JsonEncoder.withIndent('  ').convert({
        'host': 'cli',
        'sessionId': 'whatever',
        'pid': pid,
        'bootId': bootId,
        'heartbeatAt': when.toIso8601String(),
        'acquiredAt': when.toIso8601String(),
      }),
    );
  }

  AgentCli cliFor(
    StreamFunction streamFunction, {
    String? sessionName,
    Duration? inboxTickInterval,
  }) {
    return AgentCli(
      config: AgentCliConfig(
        model: testModel,
        apiKey: 'test-key',
        env: env,
        sessionRoot: '/sessions',
        providerKind: 'openai-completions',
        sessionName: sessionName,
        leaseStore: store,
        processId: 4242,
        presenceStore: presence,
        inboxTickInterval: inboxTickInterval ?? const Duration(seconds: 2),
      ),
      io: io,
      streamFunction: streamFunction,
    );
  }

  String out() => io.out.toString();

  test(
    'AC3: a live lease makes the second CLI a viewer — exact banner, '
    'mail to the owner, zero session writes, no presence, no takeover',
    () async {
      final meta = await namedSession('proj');
      await seedLiveLease(meta.path);
      // Real transcript rows so the viewer's pre-open backlog is
      // non-empty (7 rows > cap 5): the dimmed caption names the hidden
      // remainder and only the last five rows render.
      final owned = await repo.open(meta);
      for (var i = 1; i <= 7; i++) {
        await owned.appendMessage(UserMessage.text('note $i'));
      }
      final bytesBefore = (await env.readTextFile(meta.path)).valueOrNull;

      final cli = cliFor(FakeStreamFunction([]).call, sessionName: 'proj');
      final run = cli.run();
      await waitForIt(
        () => out().contains('driven by fa CLI (pid 999) since 14:32'),
        reason: 'the viewer banner identity line',
      );
      expect(
        out().contains('ALREADY DRIVEN — you are a viewer'),
        isTrue,
        reason: 'the actionable banner head names the situation',
      );
      await waitForIt(
        () => out().contains('2 earlier rows not shown'),
        reason: 'the backlog cap caption',
      );
      await waitForIt(
        () => out().contains('user: note 7'),
        reason: 'the last backlog row renders',
      );
      expect(
        out().contains('user: note 1'),
        isFalse,
        reason: 'rows beyond the cap stay hidden',
      );
      // A viewer registers no presence: the app must not think THIS
      // process drives the session.
      expect(await presence.list(), isEmpty);

      // Composer line → the owner's mailbox with CLI attribution, and
      // the session file stays byte-identical.
      io.sendLine('hello from the viewer');
      await waitForIt(
        () => out().contains('hello from the viewer'),
        reason: 'the viewer echo',
      );
      final mail = await fabric.peek('${meta.id}/main');
      expect(mail, hasLength(1));
      expect(mail.single.kind, AgentMessageKind.user);
      expect(mail.single.fromId, 'fa CLI user');
      expect(mail.single.text, 'hello from the viewer');
      expect(
        (await env.readTextFile(meta.path)).valueOrNull,
        bytesBefore,
        reason: 'a viewer never writes session bytes',
      );
      expect(
        (await store.inspect(meta.path)).lease!.bootId,
        'owner-boot',
        reason: 'the viewer never touches the owner’s lease',
      );

      io.sendLine('/exit');
      await run;
      // Even the exit must not release someone else's lease.
      expect((await store.inspect(meta.path)).state, LeaseState.live);
    },
  );

  test('AC4/AC8: a free session is acquired on first drive-open (lazy '
      'sidecar), released on /exit, and adds no idle session bytes', () async {
    final meta = await namedSession('handover');
    final bytesBefore = (await env.readTextFile(meta.path)).valueOrNull;

    final cli = cliFor(FakeStreamFunction([]).call, sessionName: 'handover');
    final run = cli.run();
    await waitForIt(
      () => out().isNotEmpty,
      reason: 'boot banner (claim already settled before it)',
    );
    expect((await store.inspect(meta.path)).state, LeaseState.live);
    expect((await store.inspect(meta.path)).lease!.pid, 4242);
    // Idle boot: the lease sidecar is the ONLY new file — the session
    // JSONL is byte-identical to the no-lease behavior.
    expect((await env.readTextFile(meta.path)).valueOrNull, bytesBefore);

    io.sendLine('/exit');
    await run;
    expect(
      (await store.inspect(meta.path)).state,
      LeaseState.free,
      reason: 'graceful exit releases the lease immediately',
    );

    // The next opener drives: fresh acquire with THIS boot's identity.
    final io2 = FakeCliIO();
    addTearDown(io2.close);
    final cli2 = AgentCli(
      config: AgentCliConfig(
        model: testModel,
        apiKey: 'test-key',
        env: env,
        sessionRoot: '/sessions',
        providerKind: 'openai-completions',
        sessionName: 'handover',
        leaseStore: store,
        processId: 7777,
      ),
      io: io2,
      streamFunction: FakeStreamFunction([]).call,
    );
    final run2 = cli2.run();
    await waitForIt(() => io2.out.isNotEmpty, reason: 'second boot banner');
    // The first process deleted the name-only session on exit (empty
    // by design), so run #2 created its own 'handover' — find the one
    // live sidecar and confirm it names the second pid.
    var sidecars = <FileInfo>[];
    for (var i = 0; i < 5000 && sidecars.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final listing = await env.listDir('/sessions/--work--');
      sidecars = listing.valueOrNull!
          .where((f) => f.name.endsWith('.owner.json'))
          .toList();
    }
    expect(sidecars, hasLength(1));
    final raw = await env.readTextFile(sidecars.single.path);
    final live = jsonDecode(raw.valueOrNull!) as Map<String, dynamic>;
    expect(live['pid'], 7777);
    expect(live['bootId'], isNot('owner-boot'));
    io2.sendLine('/exit');
    await run2;
  });

  test('AC7: an expired lease is re-acquired fresh with the dead-owner '
      'warning naming host and pid', () async {
    final meta = await namedSession('deadowner');
    await seedLiveLease(meta.path);
    // Kill the owner: freeze the sidecar 20s in the past (> 15s window).
    env.setMtime(
      store.sidecarPath(meta.path),
      DateTime.now().millisecondsSinceEpoch -
          const Duration(seconds: 20).inMilliseconds,
    );

    final fake = FakeStreamFunction([textTurn('ok')]);
    final cli = cliFor(fake.call, sessionName: 'deadowner');
    final run = cli.run();
    await waitForIt(
      () => out().contains('previous owner fa CLI (pid 999)'),
      reason: 'boot claims the stale lease with the warning',
    );
    io.sendLine('drive on');
    await waitForIt(
      () => fake.calls == 1 && !cli.isBusy,
      reason: 'the new owner runs a normal turn',
    );
    expect(
      out().contains('previous owner fa CLI (pid 999) looks dead (stale)'),
      isTrue,
      reason: 'the dead-owner warning names host + pid',
    );
    // Still driving: the fresh lease is ours (a new bootId replaced
    // the dead owner's) — asserted before /exit releases it.
    final fresh = await env.readTextFile(store.sidecarPath(meta.path));
    final live = jsonDecode(fresh.valueOrNull!) as Map<String, dynamic>;
    expect(live['bootId'], isNot('owner-boot'));
    expect(live['pid'], 4242);
    io.sendLine('/exit');
    await run;
    expect((await store.inspect(meta.path)).state, LeaseState.free);
  });

  test('E7: a headless run over a live-leased session refuses with the '
      'banner, exit 3, and no provider call', () async {
    final meta = await namedSession('headless');
    await seedLiveLease(meta.path);
    final bytesBefore = (await env.readTextFile(meta.path)).valueOrNull;
    final fake = FakeStreamFunction([textTurn('never')]);
    final cli = cliFor(fake.call, sessionName: 'headless');

    final exit = await cli.runHeadless('do the thing');
    expect(exit, 3);
    expect(
      out().contains('driven by fa CLI (pid 999)'),
      isTrue,
      reason: 'the refusal carries the banner',
    );
    expect(fake.calls, 0, reason: 'no second writer ever runs');
    expect((await env.readTextFile(meta.path)).valueOrNull, bytesBefore);
    expect((await store.inspect(meta.path)).state, LeaseState.live);
  });

  test('#2138: a refused /reset claim restores the previous session — '
      'no unleased drive follows the error panel', () async {
    // Rename #0 = the boot claim on 'first' (publishes), rename #1 =
    // the /reset claim on the fresh session (REFUSED), rename #2 = the
    // restore re-claim on 'first' (publishes).
    final meta = await namedSession('first');
    final gate = RenameGateEnv(env, failFrom: 1, failTo: 1);
    final gatedStore = FileSessionLeaseStore(env: gate);
    final cli = AgentCli(
      config: AgentCliConfig(
        model: testModel,
        apiKey: 'test-key',
        env: env,
        sessionRoot: '/sessions',
        providerKind: 'openai-completions',
        sessionName: 'first',
        leaseStore: gatedStore,
        processId: 4242,
        presenceStore: presence,
      ),
      io: io,
      streamFunction: FakeStreamFunction([]).call,
    );
    final run = cli.run();
    await waitForIt(() => out().isNotEmpty, reason: 'boot (claim settled)');

    io.sendLine('/reset');
    await waitForIt(
      () => out().contains('cannot prove this session is free'),
      reason: 'the loud refusal',
    );
    await waitForIt(
      () => out().contains('staying on the previous session'),
      reason: 'the restore — the CLI never sits on the unclaimed session',
    );

    io.sendLine('/exit');
    await run;
    // The restored session was the DRIVEN one: its lease was held on
    // exit (graceful release) and the refused session never published a
    // sidecar.
    expect(
      (await store.inspect(meta.path)).state,
      LeaseState.free,
      reason: 'exit released the RESTORED session, not a stray',
    );
    final sidecars = (await env.listDir(
      '/sessions',
    )).valueOrNull!.where((f) => f.path.endsWith('.owner.json'));
    expect(sidecars, isEmpty, reason: 'the refused session stays unleased');
  });

  test('#2138: a double-refused /reset claim STOPS the CLI cleanly — the '
      'contained boundary cannot resume an unleased drive', () async {
    // Rename #0 = the boot claim on 'first' (publishes); EVERY later
    // owner rename refuses: the /reset claim AND the restore re-claim.
    final gate = RenameGateEnv(env, failFrom: 1, failTo: 1 << 30);
    final gatedStore = FileSessionLeaseStore(env: gate);
    final cli = AgentCli(
      config: AgentCliConfig(
        model: testModel,
        apiKey: 'test-key',
        env: env,
        sessionRoot: '/sessions',
        providerKind: 'openai-completions',
        sessionName: 'first',
        leaseStore: gatedStore,
        processId: 4242,
        presenceStore: presence,
      ),
      io: io,
      streamFunction: FakeStreamFunction([]).call,
    );
    final run = cli.run();
    await waitForIt(() => out().isNotEmpty, reason: 'boot (claim settled)');

    io.sendLine('/reset');
    // No /exit: the CLI must stop BY ITSELF — the refusal is not allowed
    // to be swallowed back into an unleased REPL loop.
    await run;
    expect(
      out().contains('cannot enforce session ownership'),
      isTrue,
      reason: 'the loud refusal names the store failure',
    );
    expect(
      (await env.listDir(
        '/sessions',
      )).valueOrNull!.where((f) => f.path.endsWith('.owner.json')),
      isEmpty,
      reason: 'nothing holds a lease; nothing drives unleased after stop',
    );
    expect(await presence.list(), isEmpty);
  });

  test(
    '#2138: a headless run over an unprovable session refuses loudly '
    'with exit 4 — never the crash handler, never an unleased drive',
    () async {
      final meta = await namedSession('unprovable');
      final bytesBefore = (await env.readTextFile(meta.path)).valueOrNull;
      final gate = RenameGateEnv(env, failFrom: 0, failTo: 1 << 30);
      final gatedStore = FileSessionLeaseStore(env: gate);
      final fake = FakeStreamFunction([textTurn('never')]);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: testModel,
          apiKey: 'test-key',
          env: env,
          sessionRoot: '/sessions',
          providerKind: 'openai-completions',
          sessionName: 'unprovable',
          leaseStore: gatedStore,
          processId: 4242,
          presenceStore: presence,
        ),
        io: io,
        streamFunction: fake.call,
      );

      // The refusal MUST come back as a dedicated exit code — a throw here
      // would escape runHeadless into the crash handler (review I-2).
      final exit = await cli.runHeadless('do the thing');
      expect(exit, 4);
      expect(
        out().contains('cannot prove this session is free'),
        isTrue,
        reason: 'the loud refusal names the reason',
      );
      expect(fake.calls, 0, reason: 'no second writer ever runs');
      expect((await env.readTextFile(meta.path)).valueOrNull, bytesBefore);
    },
  );

  test('AC2: viewer composer lands in the LIVE owner transcript with '
      'attribution (two real CLIs, one writer)', () async {
    await namedSession('shared');
    final ownerFake = FakeStreamFunction([]);
    final ownerIo = FakeCliIO();
    addTearDown(ownerIo.close);
    final owner = AgentCli(
      config: AgentCliConfig(
        model: testModel,
        apiKey: 'test-key',
        env: env,
        sessionRoot: '/sessions',
        providerKind: 'openai-completions',
        sessionName: 'shared',
        leaseStore: store,
        processId: 4242,
        inboxTickInterval: _kFastTick,
      ),
      io: ownerIo,
      streamFunction: ownerFake.call,
    );
    final ownerRun = owner.run();
    await waitForIt(() => ownerIo.out.isNotEmpty, reason: 'owner boot');

    // A second CLI opens the same session: the live lease makes it a
    // viewer; its composer hands the words to the owner's agent.
    final viewer = cliFor(
      FakeStreamFunction([]).call,
      sessionName: 'shared',
      inboxTickInterval: _kFastTick,
    );
    final viewerRun = viewer.run();
    await waitForIt(
      () => out().contains('ALREADY DRIVEN — you are a viewer'),
      reason: 'viewer boot',
    );
    io.sendLine('hello from the viewer');
    await waitForIt(
      () => ownerFake.calls == 1 && !owner.isBusy,
      reason: 'the owner runs the handed-over turn',
    );
    // The owner's written turn streams back to the viewer's watch: a
    // rendered, attributed transcript row (deterministic row coverage).
    await waitForIt(
      () => out().contains('[from fa CLI user] hello from the viewer'),
      reason: 'the viewer renders the owner-run turn row',
    );
    expect(
      ownerFake.contexts.single.messages.whereType<UserMessage>().map(
        (m) => m.content is String ? m.content as String : '',
      ),
      contains(contains('[from fa CLI user] hello from the viewer')),
    );

    io.sendLine('/exit');
    await viewerRun;
    ownerIo.sendLine('/exit');
    await ownerRun;
  });

  test('AC2/#1152: a path-led viewer line is composer mail too — the owner '
      'runs it, the viewer never starts a local run', () async {
    final meta = await namedSession('shared');
    final ownerFake = FakeStreamFunction([]);
    final ownerIo = FakeCliIO();
    addTearDown(ownerIo.close);
    final owner = AgentCli(
      config: AgentCliConfig(
        model: testModel,
        apiKey: 'test-key',
        env: env,
        sessionRoot: '/sessions',
        providerKind: 'openai-completions',
        sessionName: 'shared',
        leaseStore: store,
        processId: 4242,
        inboxTickInterval: _kFastTick,
      ),
      io: ownerIo,
      streamFunction: ownerFake.call,
    );
    final ownerRun = owner.run();
    await waitForIt(() => ownerIo.out.isNotEmpty, reason: 'owner boot');

    final viewerFake = FakeStreamFunction([]);
    final viewer = cliFor(
      viewerFake.call,
      sessionName: 'shared',
      inboxTickInterval: _kFastTick,
    );
    final viewerRun = viewer.run();
    await waitForIt(
      () => out().contains('ALREADY DRIVEN — you are a viewer'),
      reason: 'viewer boot',
    );

    // The #1152 incident shape typed in viewer mode: composer mail to the
    // owner, never a local run on the watched session (viewer AC3).
    io.sendLine('${meta.path} what is inside');
    await waitForIt(
      () => ownerFake.calls == 1 && !owner.isBusy,
      reason: 'the owner runs the handed-over turn',
    );
    expect(
      ownerFake.contexts.single.messages.whereType<UserMessage>().map(
        (m) => m.content is String ? m.content as String : '',
      ),
      contains(contains('[from fa CLI user] ${meta.path} what is inside')),
    );
    expect(
      viewerFake.calls,
      0,
      reason: 'a path-led line never starts a local viewer run',
    );

    io.sendLine('/exit');
    await viewerRun;
    ownerIo.sendLine('/exit');
    await ownerRun;
  });

  test('AC4: a viewer switching to a free session exits viewer mode and '
      'drives it', () async {
    final leased = await namedSession('leased');
    final free = await namedSession('free');
    await seedLiveLease(leased.path);

    final fake = FakeStreamFunction([textTurn('ok')]);
    final cli = cliFor(
      fake.call,
      sessionName: 'leased',
      inboxTickInterval: _kFastTick,
    );
    final run = cli.run();
    await waitForIt(
      () => out().contains('ALREADY DRIVEN — you are a viewer'),
      reason: 'viewer boot',
    );

    io.sendLine('/session free');
    await waitForIt(
      () => out().contains("switched to session 'free'"),
      reason: 'the switch',
    );
    // Now a driver: the turn runs through the model, presence registers.
    io.sendLine('run for me');
    await waitForIt(
      () => fake.calls == 1 && !cli.isBusy,
      reason: 'the switched-to session drives a turn',
    );
    // Presence follows the driving session on the next tick (≈2s).
    var rows = <String, SessionPresence>{};
    for (var i = 0; i < 5000 && rows.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      rows = await presence.list();
    }
    expect(rows, hasLength(1));
    expect((await store.inspect(free.path)).state, LeaseState.live);
    // The leased session's owner lease was never touched.
    expect((await store.inspect(leased.path)).lease!.bootId, 'owner-boot');

    io.sendLine('/exit');
    await run;
  });

  test(
    'gh-2889: a /session switch into a live-leased session (viewer arm) '
    'adds ZERO bytes — the deferred restore model_change never lands',
    () async {
      // The driver boots the launch folder's free session; the target
      // lives in ANOTHER folder whose own model-state would rebind the
      // restored session (the write a viewer must never perform).
      await namedSession('here');
      final remote = await repo.create(
        JsonlSessionCreateOptions(cwd: '/other'),
      );
      await remote.appendSessionName('remote');
      final remoteMeta = await remote.getMetadata();
      await env.writeFile(
        folderModelStatePath(sessionsRoot: '/sessions', cwd: '/other'),
        '{"providerKind":"openai-completions","modelId":"folder-model",'
        '"baseUrl":"https://folder.example.test"}',
      );
      await seedLiveLease(remoteMeta.path);
      final remoteBefore = (await env.readTextFile(
        remoteMeta.path,
      )).valueOrNull;

      final cli = cliFor(
        FakeStreamFunction([]).call,
        sessionName: 'here',
        inboxTickInterval: _kFastTick,
      );
      final run = cli.run();
      await waitForIt(
        () => out().contains('Driven by') || out().isNotEmpty,
        reason: 'driver boot',
      );
      await waitForIt(
        () => cli.session != null,
        reason: 'the driver session loaded',
      );

      io.sendLine('/session remote');
      await waitForIt(
        () => cli.viewer != null && out().contains('switched to session'),
        reason: 'the switch lands in viewer mode (the live lease)',
      );
      expect(
        (await env.readTextFile(remoteMeta.path)).valueOrNull,
        remoteBefore,
        reason:
            'the switched-to viewer appends zero session bytes even when '
            'its folder model state would rebind (no model_change record)',
      );

      io.sendLine('/exit');
      await run;
    },
  );
  test('AC9: viewer row rendering, backlog cap, and stale notice text', () {
    expect(
      viewerRowText(
        const AttachedMessage(role: AttachedMessageRole.user, text: 'hi'),
      ),
      'user: hi',
    );
    expect(
      viewerRowText(
        const AttachedMessage(role: AttachedMessageRole.assistant, text: 'hey'),
      ),
      'hey',
    );
    // gh-2472: the viewer replays record text — an echoed model-facing
    // `m<N>` tag never renders, while prose survives.
    expect(
      viewerRowText(
        const AttachedMessage(
          role: AttachedMessageRole.assistant,
          text: 'm1482 Принято. Ставлю ватч на PR',
        ),
      ),
      'Принято. Ставлю ватч на PR',
    );
    expect(
      viewerRowText(
        const AttachedMessage(
          role: AttachedMessageRole.tool,
          toolName: 'read',
          text: '',
        ),
      ),
      '[tool] read',
    );
    expect(
      viewerRowText(
        const AttachedMessage(role: AttachedMessageRole.system, text: 'note'),
      ),
      'note',
    );

    final rows = List.generate(
      7,
      (i) => AttachedMessage(role: AttachedMessageRole.assistant, text: 'r$i'),
    );
    final (kept, caption) = viewerBacklogSlice(rows, false);
    expect(kept.map((m) => m.text), ['r2', 'r3', 'r4', 'r5', 'r6']);
    expect(caption, contains('2 earlier rows not shown'));
    expect(viewerBacklogSlice(rows, true), (rows, null));
    expect(viewerBacklogSlice(rows.take(2).toList(), false).$2, isNull);

    expect(
      viewerStaleNotice(
        SessionLease(
          host: 'cli',
          sessionId: 's',
          pid: 999,
          bootId: 'b',
          heartbeatAt: '',
          acquiredAt: '',
        ),
      ),
      contains('the driving fa CLI (pid 999) looks dead'),
    );
    expect(
      viewerSendRefusal(
        SessionLease(
          host: 'cli',
          sessionId: 's',
          pid: 999,
          bootId: 'b',
          heartbeatAt: '',
          acquiredAt: '',
        ),
      ),
      allOf(
        contains('the driving fa CLI (pid 999) looks dead'),
        contains('message NOT sent'),
        contains('reopen this session to drive it'),
      ),
      reason: 'gh-2889: a stale viewer never delivers into a dead mailbox',
    );
  });

  test('AC9: the viewer tick prints the stale notice exactly once when '
      'the owner dies mid-view', () async {
    final meta = await namedSession('tickflip');
    await seedLiveLease(meta.path);
    final cli = cliFor(
      FakeStreamFunction([]).call,
      sessionName: 'tickflip',
      inboxTickInterval: _kFastTick,
    );
    final run = cli.run();
    await waitForIt(
      () => out().contains('ALREADY DRIVEN — you are a viewer'),
      reason: 'viewer boot',
    );

    // The owner dies: freeze the sidecar beyond the 15s window.
    env.setMtime(
      store.sidecarPath(meta.path),
      DateTime.now().millisecondsSinceEpoch -
          const Duration(seconds: 20).inMilliseconds,
    );
    await waitForIt(
      () => out().contains('looks dead — reopen this session to drive it'),
      reason: 'the live→stale flip notice',
    );
    // 300ms ≈ 15 fast ticks: an order more than the single tick a
    // per-tick re-print would need, so the once-only property holds
    // under far more probing than the old 5s sleep over 2s ticks.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(
      'looks dead — reopen'.allMatches(out()).length,
      1,
      reason: 'the notice prints once, not every tick',
    );
    io.sendLine('/exit');
    await run;
  });

  test('#2256: the viewer surfaces the re-anchor when the primary is '
      'rewritten under the watch, then keeps streaming', () async {
    final meta = await namedSession('reanchor');
    final owner = await repo.open(meta);
    await owner.appendMessage(UserMessage.text('pre-rewrite row'));
    await seedLiveLease(meta.path);
    final cli = cliFor(
      FakeStreamFunction([]).call,
      sessionName: 'reanchor',
      inboxTickInterval: _kFastTick,
    );
    final run = cli.run();
    await waitForIt(
      () => out().contains('ALREADY DRIVEN — you are a viewer'),
      reason: 'viewer boot',
    );
    await waitForIt(
      () => out().contains('pre-rewrite row'),
      reason: 'the backlog tail',
    );

    // Rotation: the primary is renamed away and a fresh one seeded with
    // ONLY the header — the watcher must re-anchor, print the recovery
    // notice, and stream the post-rewrite rows (today it freezes over
    // the dead cursor forever).
    final lines = await env.readTextLines(meta.path);
    await env.writeFile(meta.path, '${lines.valueOrNull!.first}\n');
    await owner.appendMessage(UserMessage.text('post-rewrite row'));
    await waitForIt(
      () => out().contains(sessionReanchorNotice),
      reason: 'the re-anchor recovery notice',
    );
    await waitForIt(
      () => out().contains('post-rewrite row'),
      reason: 'streaming resumed after the re-anchor',
    );

    io.sendLine('/exit');
    await run;
  });

  test('heartbeat: losing the lease mid-run demotes this CLI to a viewer '
      'of the new owner', () async {
    final meta = await namedSession('stolen');
    final cli = cliFor(
      FakeStreamFunction([]).call,
      sessionName: 'stolen',
      inboxTickInterval: _kFastTick,
    );
    final run = cli.run();
    var live = LeaseInspect.free();
    for (var i = 0; i < 5000 && live.state != LeaseState.live; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      live = await store.inspect(meta.path);
    }
    expect(live.state, LeaseState.live, reason: 'the boot claim');

    // Another host takes the expired lease under us; our next heartbeat
    // misses and must demote.
    await seedLiveLease(meta.path, pid: 31337, bootId: 'new-owner');
    await waitForIt(
      () => out().contains('lease: lost — another host is driving'),
      reason: 'the demotion notice',
    );
    await waitForIt(
      () => out().contains('driven by fa CLI (pid 31337)'),
      reason: 'the viewer banner of the new owner',
    );
    // The demoted composer routes to the new owner's mailbox.
    io.sendLine('anyone there?');
    await waitForIt(
      () => out().contains('anyone there?'),
      reason: 'the viewer echo',
    );
    final mail = await fabric.peek('${meta.id}/main');
    expect(mail.single.fromId, 'fa CLI user');
    expect(mail.single.text, 'anyone there?');
    io.sendLine('/exit');
    await run;
    // A viewer's exit never releases the new owner's lease.
    expect((await store.inspect(meta.path)).lease!.bootId, 'new-owner');
  });

  test(
    '#2257: a stalled heartbeat cannot pile up or re-enter demotion',
    () async {
      final meta = await namedSession('stalled-beat');
      final gate = _HiccupGateEnv(env);
      final gatedStore = FileSessionLeaseStore(env: gate);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: testModel,
          apiKey: 'test-key',
          env: env,
          sessionRoot: '/sessions',
          providerKind: 'openai-completions',
          sessionName: 'stalled-beat',
          leaseStore: gatedStore,
          processId: 4242,
          presenceStore: presence,
          // 20ms tick: 3 failing beats land in ~120ms instead of ~12s of
          // real wall at the production 2s default. Same beat semantics —
          // the every-other-tick wiring and the alarm-every-3 logic run
          // unmodified, just faster.
          inboxTickInterval: _kFastTick,
        ),
        io: io,
        streamFunction: FakeStreamFunction([]).call,
      );
      final run = cli.run();
      await waitForIt(
        () async => (await gatedStore.inspect(meta.path)).lease?.pid == 4242,
        reason: 'the boot claim',
      );

      // A rival owns the sidecar, but reading that verdict stalls past the
      // next heartbeat tick. Only one beat may be in flight while blocked.
      await seedLiveLease(meta.path, pid: 31337, bootId: 'new-owner');
      gate.sidecarReadBarrier = Completer<void>();
      await waitForIt(
        () => gate.blockedSidecarReads == 1,
        reason: 'the first stalled heartbeat',
      );
      await Future<void>.delayed(const Duration(milliseconds: 450));
      expect(
        gate.blockedSidecarReads,
        1,
        reason: 'the next inbox tick does not queue another heartbeat',
      );

      gate.sidecarReadBarrier!.complete();
      await waitForIt(
        () => out().contains('lease: lost — another host is driving'),
        reason: 'the stalled beat demotes after the read resumes',
      );
      await waitForIt(
        () => out().contains('driven by fa CLI (pid 31337)'),
        reason: 'the new owner viewer banner',
      );

      // A second demotion would leave two live watch streams. Append one
      // row through the repository and prove that it is rendered once.
      final owned = await repo.open(meta);
      await owned.appendMessage(UserMessage.text('after demote'));
      await waitForIt(
        () => out().contains('user: after demote'),
        reason: 'the viewer watch delivers the appended row',
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect('user: after demote'.allMatches(out()).length, 1);
      expect(
        'lease: lost — another host is driving'.allMatches(out()).length,
        1,
      );

      io.sendLine('/exit');
      await run;
    },
  );

  test(
    'the production inbox tick stays at 2s — lease beat ≈4s in the 15s window',
    () {
      final config = AgentCliConfig(
        model: testModel,
        apiKey: '[REDACTED:Sensitive-Value]',
        env: MemoryExecutionEnv(cwd: '/work'),
        sessionRoot: '/sessions',
      );
      expect(config.inboxTickInterval, const Duration(seconds: 2));
    },
  );

  test(
    '#2257: a heartbeat sidecar IO hiccup does NOT demote the owner — alarm fires, lease stays held, no lie printed',
    () async {
      final meta = await namedSession('hiccup');
      final gate = _HiccupGateEnv(env);
      final gatedStore = FileSessionLeaseStore(env: gate);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: testModel,
          apiKey: 'test-key',
          env: env,
          sessionRoot: '/sessions',
          providerKind: 'openai-completions',
          sessionName: 'hiccup',
          leaseStore: gatedStore,
          processId: 4242,
          presenceStore: presence,
          // Same 20ms cadence compression as the stalled-beat rig above.
          inboxTickInterval: _kFastTick,
        ),
        io: io,
        streamFunction: FakeStreamFunction([]).call,
      );
      final run = cli.run();
      var live = LeaseInspect.free();
      for (var i = 0; i < 5000 && live.state != LeaseState.live; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        live = await gatedStore.inspect(meta.path);
      }
      expect(live.state, LeaseState.live, reason: 'the boot claim');
      final ours = (await env.readTextFile(
        gatedStore.sidecarPath(meta.path),
      )).valueOrNull!;
      final ourBootId = (jsonDecode(ours) as Map<String, dynamic>)['bootId'];

      // From here the sidecar READ hiccups persistently: every beat fails
      // with a fs error, but ownership must stand (AC1/AC2).
      gate.failingSidecarReads = 1 << 30;
      await waitForIt(
        () => out().contains('lease heartbeat failing — fs error:'),
        reason: 'the persistent-failure alarm (AC2)',
      );
      await waitForIt(
        () => out().split('lease heartbeat failing').length > 2,
        reason: 'the alarm re-fires while the failure persists',
      );
      expect(
        out().contains('another host is driving'),
        isFalse,
        reason: '#2257: an IO hiccup is not a loss — no demote, no lie',
      );
      expect(
        out().contains('Driven by'),
        isFalse,
        reason: 'no viewer transition happened',
      );
      final now = (await env.readTextFile(
        gatedStore.sidecarPath(meta.path),
      )).valueOrNull!;
      expect(
        (jsonDecode(now) as Map<String, dynamic>)['bootId'],
        ourBootId,
        reason: 'the sidecar still names us — the owner kept the lease',
      );
      io.sendLine('/exit');
      await run;
    },
  );

  test(
    'gh-2889: a stale viewer refuses the composer loudly — the message '
    'never lands in the dead owner inbox, the notice stays once-only',
    () async {
      final meta = await namedSession('deadv');
      await seedLiveLease(meta.path);
      final cli = cliFor(
        FakeStreamFunction([]).call,
        sessionName: 'deadv',
        inboxTickInterval: _kFastTick,
      );
      final run = cli.run();
      await waitForIt(
        () => out().contains('ALREADY DRIVEN — you are a viewer'),
        reason: 'viewer boot',
      );

      // The owner dies: freeze the sidecar beyond the 15s window so the
      // 2s tick flips the viewer stale.
      env.setMtime(
        store.sidecarPath(meta.path),
        DateTime.now().millisecondsSinceEpoch -
            const Duration(seconds: 20).inMilliseconds,
      );
      await waitForIt(
        () => out().contains('looks dead — reopen this session to drive it'),
        reason: 'the live→stale flip notice',
      );

      io.sendLine('message for the dead owner');
      await waitForIt(
        () => out().contains(viewerSendRefusal(cli.viewer!.lease)),
        reason: 'the stale-send refusal names the dead owner',
      );
      expect(
        out().contains('message NOT sent'),
        isTrue,
        reason: 'the refusal states the message was not delivered',
      );
      final inbox = await env.listDir(
        '/sessions/--work--/messages/${FileMessagingRepository.sanitizeAgentId('${meta.id}_main')}/inbox',
      );
      expect(
        inbox.valueOrNull ?? const [],
        isEmpty,
        reason: 'nothing is written for a dead owner to read',
      );
      expect(
        'looks dead — reopen'.allMatches(out()).length,
        1,
        reason: 'the refusal does not duplicate the once-only notice',
      );

      io.sendLine('/exit');
      await run;
    },
  );
}

/// The #2257 rig: makes the next N sidecar READS fail with a raw fs
/// error while everything else delegates to the shared memory env —
/// the lease store sees IO hiccups on `.owner.json` reads only.
final class _HiccupGateEnv implements ExecutionEnv, RenamableFileSystem {
  _HiccupGateEnv(this._delegate);

  final MemoryExecutionEnv _delegate;

  /// The next N `.owner.json` reads fail. 0 = reads pass through.
  int failingSidecarReads = 0;

  /// Optional open gate for stalled-I/O coverage. Reads arriving while it
  /// is non-null wait on the same completer and are counted before waiting.
  Completer<void>? sidecarReadBarrier;
  int blockedSidecarReads = 0;

  @override
  Future<Result<String, FileError>> readTextFile(String path) async {
    final barrier = sidecarReadBarrier;
    if (barrier != null && path.endsWith('.owner.json')) {
      blockedSidecarReads++;
      await barrier.future;
    }
    if (failingSidecarReads > 0 && path.endsWith('.owner.json')) {
      failingSidecarReads--;
      return Err(const FileError(FileErrorCode.unknown, 'sidecar read hiccup'));
    }
    return _delegate.readTextFile(path);
  }

  @override
  Future<Result<void, FileError>> renamePath(String from, String to) =>
      _delegate.renamePath(from, to);

  @override
  String get cwd => _delegate.cwd;

  @override
  Future<Result<String, FileError>> absolutePath(String path) =>
      _delegate.absolutePath(path);

  @override
  Future<Result<String, FileError>> joinPath(List<String> parts) =>
      _delegate.joinPath(parts);

  @override
  Future<Result<Uint8List, FileError>> readBinaryFile(String path) =>
      _delegate.readBinaryFile(path);

  @override
  Future<Result<List<String>, FileError>> readTextLines(
    String path, {
    int? maxLines,
  }) => _delegate.readTextLines(path, maxLines: maxLines);

  @override
  Future<Result<void, FileError>> writeBinaryFile(
    String path,
    Uint8List content,
  ) => _delegate.writeBinaryFile(path, content);

  @override
  Future<Result<void, FileError>> writeFile(String path, String content) =>
      _delegate.writeFile(path, content);

  @override
  Future<Result<void, FileError>> appendFile(String path, String content) =>
      _delegate.appendFile(path, content);

  @override
  Future<Result<FileInfo, FileError>> fileInfo(String path) =>
      _delegate.fileInfo(path);

  @override
  Future<Result<List<FileInfo>, FileError>> listDir(String path) =>
      _delegate.listDir(path);

  @override
  Future<Result<bool, FileError>> exists(String path) => _delegate.exists(path);

  @override
  Future<Result<void, FileError>> createDir(
    String path, {
    bool recursive = true,
  }) => _delegate.createDir(path, recursive: recursive);

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) => _delegate.remove(path, recursive: recursive, force: force);

  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) => _delegate.exec(command, options: options);
}
