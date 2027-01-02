// Run-lifecycle helpers of [AgentCli] — the pieces of the [AgentCli.run]
// boot/teardown that are not the REPL loops themselves (those live in
// agent_cli_repl_boot.dart): live-session presence, the inbox watcher
// timer, REPL teardown, headless job draining, and the context load.
// Split out of `agent_cli.dart` to keep it under the repo's line gate.
// A facade library importing `agent_cli.dart`, so the extension reaches
// the class's public/@internal surface with no other change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../context.dart';
import '../cube/cube.dart';
import '../prompts/project_context.dart';
import '../session/attach/session_presence.dart';
import '../task/task.dart';
import 'agent_cli.dart';
import 'headless_config.dart';
import 'prompt_templates.dart';
import '../tools/shell_jobs.dart';

typedef StoreSessionId = ({SessionPresenceStore store, String sessionId});

/// E5 (gh-2869): how many consecutive zero-clock-progress wakes the
/// drain's forward sleep tolerates before declaring its
/// `waitingSleep`/clock double broken and failing fast with a
/// diagnostic. Real OS timers always advance the wall clock
/// eventually; only a hostile synthetic double stalls it outright.
const _headlessDrainMaxNoProgressWakes = 200;

extension AgentCliLifecycle on AgentCli {
  /// Live-session presence: this process now owns the session — the Fa
  /// app (sharing the sessions root) marks it live and can attach. The
  /// heartbeat refreshes on the inbox timer; unregistering happens in
  /// [teardownAfterRepl] (crash coverage is the staleness window).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<StoreSessionId?> registerLivePresence() async {
    final store = config.presenceStore;
    final sessionId = session?.cachedId;
    if (store != null && sessionId != null && viewer == null) {
      await store.register(sessionId, pid: config.processId);
      return (store: store, sessionId: sessionId);
    }
    return null;
  }

  /// The inbox watcher: incoming inter-agent mail while IDLE wakes the
  /// agent into a turn (mid-run mail is delivered by the steering poll).
  /// The same tick refreshes the presence heartbeat (every other tick ≈
  /// 4s, well inside the 15s staleness window).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Timer startInboxWatcher() {
    var heartbeatTick = 0;
    return Timer.periodic(config.inboxTickInterval, (_) {
      // Viewer mode: follow the lease only — the owner's mail, presence,
      // and orphan reclaims are the OWNER's job, never a viewer's.
      if (viewer != null) {
        unawaited(viewerTick());
        return;
      }
      unawaited(reclaimOrphanFabricMail());
      unawaited(wakeOnInboxMail());
      // gh-970: reminders/sibling mail that fired into a FINISHED child's
      // inbox resume that child in its own session (no-op without the
      // child-resume wiring).
      unawaited(subagentManager.wakeChildrenWithPendingMail());
      // #437: wedge watchdog for mid-run steering + the idle wake for
      // steering recovered from the previous session.
      checkPendingSteeringHealth();
      wakeOnRecoveredSteering();
      if (heartbeatTick++ % 2 == 0) {
        // Touches the CURRENT session's row and re-registers after a
        // /session switch (a viewer keeps no row at all).
        unawaited(touchPresenceForCurrentSession());
        // The messaging-fabric heartbeat: agent_directory reports this
        // instance as live even when no mail is pending.
        touchFabricHeartbeat();
      } else {
        // Our lease heartbeat (≈4s, inside the 15s window): a
        // LeaseBeatLost means the lease was lost — demote to viewer.
        // An IO hiccup keeps ownership and retries (#2257).
        unawaited(leaseHeartbeat());
      }
    });
  }

  /// Input ended (EOF) or the REPL is shutting down: never leave a tool
  /// call waiting on an answer that cannot arrive.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> teardownAfterRepl(
    StreamSubscription<dynamic> interruptSub,
    StreamSubscription<dynamic> taskSub,
    Timer inboxTimer,
  ) async {
    // gh-2168 bounded-exit: quitting never waits out an in-flight run. A
    // mid-run EOF lands here without ever passing `/exit`, so fire the
    // quit abort at the boundary: the run's — or a bare compaction's —
    // cancel token goes off now, the settle lands during the preamble
    // below, and the wait stays bounded even for a token-ignoring
    // provider (a partial transcript is persisted by the run's own
    // abort handling).
    abortRequested = true;
    abortRunOrCompaction();
    cancelPendingAnswers();
    hubTeardown();
    await stopNetworkPresenceFor(this);
    unawaited(subagentBoardSub?.cancel());
    subagentBoardSub = null;
    subagentBoard.dispose();
    // issue #2415: the deferred-receipt retry timer must never hold the
    // event loop past exit. Untouched when no boot reached the trail.
    try {
      scheduledReceipts.dispose();
    } on Error {
      // The `late final` trail was never initialized (no boot reached the
      // wake path) — nothing to release.
    }
    await releasePowerAssertions();
    final exitSpec = cubeEnv.activeSpec;
    if (exitSpec != null) {
      try {
        await CubeCacheManager(cubeEnv, exitSpec).save();
      } on Object catch (error) {
        io.writeln('cube: cache save failed: $error');
      }
    }
    await interruptSub.cancel();
    await taskSub.cancel();
    inboxTimer.cancel();
    // gh-2168: the run was aborted above — settle bounded, never wedged
    // (the SIGINT path's same bound; close order below is unchanged:
    // drain → usage fold → seal → exit).
    await waitForIdle();
    // Live-session presence off: the session stops being "running in
    // the CLI" for app viewers.
    await extSessionEndBounded();
    if (livePresence != null) {
      await livePresence!.store.unregister(livePresence!.sessionId);
      livePresence = null;
    }
    // Lease bookkeeping: release OUR lease (graceful exit, #428); a
    // viewer never touches the owner's lease.
    await releaseSessionLease();
    // herdr pane registration (issue #1481): released exactly once, real
    // quit only — awaited so process exit cannot cut the report.
    await herdrRelease();
    // A session nobody wrote to leaves no file behind (never a viewer's
    // call — the owner's file is not ours to delete).
    if (viewer == null) await deleteSessionIfEmpty();
    // gh-1241: close the usage segment AFTER the empty-session cleanup —
    // a deleted session has no chain to fold and no artifact should
    // outlive it.
    await flushUsageLedger();
    // gh-2632: the leg-economics exit line — REPL exit and wire-serve
    // session close both land here (the wire-serve teardown mirrors the
    // REPL close).
    printRunUsageLine();
    // gh-1590: the REPL close flushes the coalesced job-board snapshot
    // and disarms the throttle's trailing leg — the last thing the
    // process does must never be a pending ledger write. The obligations
    // ledger and the subagent registry flush the same way.
    await flushJobBoardPersist();
    await flushObligationsLedger();
    await subagentManager.flushPersist();
    // gh-2097: drain the diagnostic-append chain — a compaction post-
    // mortem must never lose its last lines to the process exit.
    await flushDiagnosticLog();
    // gh-1589 (REG-2): the REPL path seals with the SAME implementation
    // and the SAME close order as headless — drain → usage fold → seal →
    // exit. One invariant, both exits, no divergent variants.
    sealSessionForExit();
    // After the seal: no further transcript appends, so the learned name's
    // stat pair stays valid for the next boot / the network catalog.
    await mirrorSessionNameToIndex();
  }

  /// Warm the endpoint metadata (model list, dial features, reported
  /// limits) BEFORE the first turn; failures are silent — the catalog
  /// defaults keep applying.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> warmModelCacheQuietly() async {
    try {
      await refreshModelCache();
    } on Object {
      // Swallowed: see refreshModelCache.
    }
  }

  /// Background jobs (kimi's print-mode): don't exit while agents are in
  /// flight. Settled jobs inject async-result messages through the
  /// listener (re-wake runs), so loop until every job is terminal and
  /// those reaction runs settle too (capped like kimi's drain limit).
  ///
  /// gh-1459: live background SHELL jobs (`bash background:true`) drain
  /// the same way — their settles ride the same fresh-turn notice path
  /// (`onShellJobSettled`) — and BOTH loops share ONE wall-clock ceiling
  /// (`headless.shellJobDrainMs`, default 30 min): a job that never
  /// settles (an infinite watch-loop) cannot hang headless forever. Past
  /// the ceiling the loop gives up and the detach summary below applies.
  /// `shellJobDrainMs: 0` is the shell-job kill switch: live shell jobs
  /// detach immediately, while the pre-existing subagent drain stays
  /// unconditional.
  ///
  /// gh-1459 ask #4: while the drain waits, every
  /// `headless.shellJobQuietMs` (default 5 min) of a still-running
  /// awaited shell job steers ONE compact system-notice (elapsed + log
  /// tail + the bash_job escape hatch) into a fresh turn — the model can
  /// keep waiting, inspect, or kill instead of blocking blindly to the
  /// ceiling. A notice is skipped when the model itself probed the job
  /// (a `bash_job status/output` call bumps
  /// [ShellJobEntry.probeGeneration]) since the last consumed threshold —
  /// one steer budget per crossing, never a spam loop.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> awaitHeadlessBackgroundJobs() async {
    final drainMs = config.headless.shellJobDrainMs;
    // gh-1459 rework: `0` is the SHELL-job kill switch — the pre-existing
    // subagent drain stays unconditional (see `_headlessDrainAction`).
    final shellDrainDisabled = drainMs == 0;
    // gh-3227 AC4: the deadline is NOT fixed for the whole drain anymore —
    // a settle/liveness reaction turn that SPAWNS new background work
    // advances it (below), so a stage-2 job gets a full `drainMs` window
    // instead of the leftover tail of the previous job's clock (gh-3224:
    // a rerun started at 08:28:28 detached mid-shard at 08:39:00).
    var deadline = waitingClock().add(Duration(milliseconds: drainMs));
    // Spawn tracking: the newest shell-job start seen so far + the
    // subagent ids seen so far. A reaction turn leaving either changed
    // means it spawned new work (TaskJob carries no timestamp — ids are
    // unique, so membership is the honest test there).
    var shellStartHighWater = _headlessLatestShellStart();
    var knownSubagentIds = _headlessSubagentIds();
    var deadlineRefreshes = 0;
    final liveness = _HeadlessDrainLiveness(config.headless.shellJobQuietMs);
    var namedWaiting = false;
    var reactions = 0;
    // gh-2869 I1 (wall-clock authority): the loop ends only when nothing
    // is active (exit), the `shellJobDrainMs` ceiling spends (detach), or
    // the defensive reaction cap fires (I3) — never on a count of
    // timer-wake iterations, early OS wakes, or probe-skipped buckets.
    while (true) {
      if (_headlessDrainAction(
            deadline,
            shellDrainDisabled: shellDrainDisabled,
          ) !=
          HeadlessDrainAction.drain) {
        break;
      }
      // The #1055-parity waiting line, once per drain: the run stays
      // alive for these and says so.
      if (!namedWaiting) {
        namedWaiting = true;
        await _nameHeadlessWaiting();
        // The ONE model-visible drain-entry notice (gh-2494), alongside
        // the host line: at the decision point the model is told the
        // drain is active and ending the turn is correct. Shell-scoped —
        // a subagent-only drain teaches nothing about shell jobs.
        _steerHeadlessDrainNotice();
      }
      // gh-2869 I3: a round counts against the safety cap ONLY when an
      // actual reaction run started (a settled job's or a steered
      // liveness notice's reaction turn). Raw timer wakes, early OS
      // wakes, and probe-skipped quiet crossings cost zero.
      if (await _headlessDrainRound(
        deadline,
        liveness,
        shellDrainDisabled: shellDrainDisabled,
      )) {
        reactions++;
      }
      // gh-3227 AC4: a reaction turn spawned new background work — often
      // BETWEEN the settle and this wake (the whole settle→notice→spawn
      // run pipeline can complete inside the round's sleep leg, leaving
      // `isBusy` false at the isBusy check), so the spawn check runs on
      // EVERY wake, not only on counted reaction rounds. The new stage
      // earns a full `drainMs` window from now; a passive drain (liveness
      // turns that spawn nothing, gh-1459's never-settling watch-loop)
      // never refreshes and still detaches at the ORIGINAL ceiling.
      // Bounded by the defensive reaction cap, same as the rounds.
      if (!shellDrainDisabled &&
          deadlineRefreshes < headlessDrainReactionCap &&
          headlessDrainSpawnedNewWork(
            shellStartedHighWater: shellStartHighWater,
            shellStartedAts: [for (final job in shellJobs.jobs) job.startedAt],
            knownSubagentIds: knownSubagentIds,
            subagentIds: _headlessSubagentIds(),
          )) {
        deadline = headlessDrainRefreshedDeadline(
          deadline: deadline,
          now: waitingClock(),
          drainMs: drainMs,
        );
        shellStartHighWater = _headlessLatestShellStart();
        knownSubagentIds = _headlessSubagentIds();
        deadlineRefreshes++;
      }
      if (reactions >= headlessDrainReactionCap) break;
    }
    // The loop can also end because the defensive reaction cap exhausted
    // while the wall-clock ceiling still had budget — thread the real
    // cause into the detach line instead of always blaming the ceiling.
    final reactionCapEnded =
        _headlessDrainAction(
          deadline,
          shellDrainDisabled: shellDrainDisabled,
        ) ==
        HeadlessDrainAction.drain;
    await finishHeadlessDrain(drainMs, reactionCapEnded: reactionCapEnded);
  }

  /// The active shell jobs of this drain round: still running and still
  /// owed a model-facing settle notice (gh-1459 — a suppressed job's
  /// result already landed in-turn; it is not a waiter).
  List<ShellJobEntry> _headlessActiveShellJobs() => [
    for (final job in shellJobs.jobs)
      if (job.isRunning && job.notifyOnSettle) job,
  ];

  /// The newest shell-job start this drain has seen (gh-3227 AC4 spawn
  /// tracking) — null when the registry holds no jobs.
  DateTime? _headlessLatestShellStart() {
    DateTime? latest;
    for (final job in shellJobs.jobs) {
      if (latest == null || job.startedAt.isAfter(latest)) {
        latest = job.startedAt;
      }
    }
    return latest;
  }

  /// Every subagent job id this drain has seen (gh-3227 AC4 spawn
  /// tracking — [TaskJob] carries no timestamp, membership is the test).
  Set<String> _headlessSubagentIds() => {
    for (final job in taskConfig.jobManager.jobs) job.id,
  };

  bool _headlessSubAgentsActive() => taskConfig.jobManager.jobs.any(
    (job) =>
        job.status == TaskJobStatus.queued ||
        job.status == TaskJobStatus.running,
  );

  /// One round of the pure drain decision (gh-1459): active jobs keep
  /// draining while the ceiling has budget; nothing active exits; a
  /// spent ceiling detaches. With the shell-job kill switch (`0`) live
  /// shell jobs detach at once while in-flight subagents keep the
  /// legacy unconditional drain.
  ///
  /// gh-2869: a wake within [headlessDrainEarlyWakeToleranceMs] of the
  /// deadline decides AS the deadline (coherent boundary arrival, I2) —
  /// a real timer waking a few ms early must never spin the loop past
  /// the spent ceiling.
  HeadlessDrainAction _headlessDrainAction(
    DateTime deadline, {
    required bool shellDrainDisabled,
  }) {
    final now = waitingClock();
    final atDeadline =
        deadline.difference(now) <=
        const Duration(milliseconds: headlessDrainEarlyWakeToleranceMs);
    return headlessJobDrainAction(
      hasActiveSubAgents: _headlessSubAgentsActive(),
      hasActiveShellJobs: _headlessActiveShellJobs().isNotEmpty,
      now: atDeadline ? deadline : now,
      deadline: deadline,
      shellDrainDisabled: shellDrainDisabled,
    );
  }

  /// The `⏳ waiting: …` line (#1055 parity), once per drain.
  Future<void> _nameHeadlessWaiting() async {
    final snap = await waiting.snapshot();
    io.writeln('⏳ waiting: ${waiting.describe(snap)}');
  }

  /// Emits the ONE model-visible drain-entry notice (gh-2494): queued
  /// through the cap-exempt notice lane (`Agent.steerNotice`) while the
  /// host is idle, so it is delivered at the settle reaction run's start
  /// poll — the wake turn costs zero extra model calls and the settle
  /// notice wins alongside it. Never a fresh run: starting one here
  /// would contradict the end-turn contract the notice itself teaches.
  /// Eligibility mirrors the shell-job scope of the drain: only live,
  /// notification-eligible shell jobs promise a settle wake; a
  /// subagent-only drain emits nothing, and the `shellJobDrainMs: 0`
  /// kill switch detaches at the action check before this runs. Quiet
  /// facts ride the builder's honest branching. Emitted once per drain
  /// (the `namedWaiting` round), so multiple jobs and later rounds cannot
  /// duplicate it; the command body and log tail never join it.
  void _steerHeadlessDrainNotice() {
    final active = _headlessActiveShellJobs();
    if (active.isEmpty) return;
    agent.steerNotice(
      UserMessage.text(
        headlessDrainActiveNoticeText(
          jobIds: [for (final job in active) job.id],
          quietMs: config.headless.shellJobQuietMs,
          drainMs: config.headless.shellJobDrainMs,
        ),
      ),
    );
  }

  /// One drain round: wait for every active settle at once — bounded by
  /// the remaining ceiling AND by the next liveness threshold (ask #4),
  /// so a due steer fires on cadence even while the job keeps running —
  /// then steer due liveness notices BEFORE awaiting the reaction run.
  /// A settle notice starts its reaction run one event-loop turn after
  /// the wake (the registry's settle listener leg); the zero-delay pump
  /// lets it land first.
  ///
  /// Returns whether an actual reaction run started (gh-2869 I3): the
  /// settle or a steered liveness notice re-entered the model (`isBusy`
  /// after the wake). A pure timer wake — a boundary arrived at without
  /// a runnable reaction, e.g. a probe-suppressed crossing — returns
  /// false and costs zero safety-cap budget.
  Future<bool> _headlessDrainRound(
    DateTime deadline,
    _HeadlessDrainLiveness liveness, {
    required bool shellDrainDisabled,
  }) async {
    final subActive = _headlessSubAgentsActive();
    final shellActive = _headlessActiveShellJobs();
    final waits = <Future<void>>[
      if (subActive) taskConfig.jobManager.settled,
      for (final job in shellActive) job.settled,
    ];
    if (shellDrainDisabled && subActive) {
      // The `0` kill switch is shell-job-scoped: a subagent-only round
      // is the legacy pre-gh-1459 drain — await the settles directly,
      // with no ceiling sleep (a zero deadline would wake it at once
      // and spin the reaction cap).
      await Future.wait(waits);
    } else {
      // gh-2869 I2: the sleep leg arrives at its boundary monotonically
      // forward — an OS timer waking `Future.delayed` a few ms early
      // counts the boundary reached within
      // [headlessDrainEarlyWakeToleranceMs], and a larger undershoot
      // re-sleeps the remaining delta — never completing the round on
      // a sub-threshold wake, so a boundary can never burn loop
      // iterations on unconsumed micro-sleeps. When the settle leg wins
      // the race the sleep leg is abandoned: at most its one in-flight
      // sleep parks, exactly like the pre-gh-2869 dangling
      // `waitingSleep`.
      var sleepAbandoned = false;
      Future<void> sleepToBoundary() async {
        var noProgressWakes = 0;
        while (!sleepAbandoned) {
          final now = waitingClock();
          final wake = liveness.wakeIn(shellActive, now, deadline);
          final steerDue = _headlessSteerDue(shellActive, liveness);
          final boundary = headlessDrainSleepBoundary(
            now: now,
            wake: wake,
            steerDue: steerDue,
            deadline: deadline,
          );
          await waitingSleep(
            headlessDrainRoundSleep(
              wake: wake,
              steerDue: steerDue,
              remainingCeiling: deadline.difference(now),
            ),
          );
          final after = waitingClock();
          if (headlessDrainBoundaryReached(after: after, boundary: boundary)) {
            return;
          }
          // E5: a wake that advances the clock not at all (a broken
          // synthetic `waitingSleep`/clock double) is bounded — fail
          // fast with a diagnostic instead of hanging the run.
          if (!after.isAfter(now) &&
              ++noProgressWakes > _headlessDrainMaxNoProgressWakes) {
            throw StateError(
              'headless drain forward sleep made no clock progress '
              '($noProgressWakes wakes at $after, boundary $boundary) — '
              'a broken waitingSleep/clock double, failing fast',
            );
          }
        }
      }

      await Future.any([Future.wait(waits), sleepToBoundary()]);
      sleepAbandoned = true;
    }
    await Future<void>.delayed(Duration.zero);
    await _steerHeadlessLiveness(shellActive, liveness);
    if (isBusy) {
      await settled;
      await afterRun();
      return true;
    }
    return false;
  }

  /// The drain wrap-up (gh-1459): a settle notice that landed outside a
  /// drain round (the window between the last active check and here)
  /// still starts its reaction run — never return mid-run — and anything
  /// still live was cut short by the ceiling OR by the defensive
  /// reaction cap (gh-2869, which cannot fire during normal
  /// `shellJobDrainMs`/`shellJobQuietMs` operation) racing the same wall
  /// budget: name the actual cause once (`_finish` threads
  /// [reactionCapEnded]), then let the detach summary name the jobs
  /// — the documented degradation, never a silent hang.
  ///
  /// gh-1589: the fence goes up FIRST (I2/E1) — a settle landing in this
  /// method's check-to-return window (the registry's settle listener
  /// defers one event-loop turn) must classify as bookkeeping-only, not
  /// start a reaction run nobody waits for. A reaction run ALREADY in
  /// flight is unaffected: the `isBusy` leg below still awaits it, and
  /// the seal in `runHeadless`' finally lands strictly after its
  /// `afterRun` (E3).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> finishHeadlessDrain(
    int drainMs, {
    required bool reactionCapEnded,
  }) async {
    io.writeln(
      'DEBUG finish t=${DateTime.now().millisecondsSinceEpoch % 100000} isBusy=$isBusy active=${_headlessActiveShellJobs().length}',
    );
    sealReactionRuns();
    if (isBusy) {
      await settled;
      await afterRun();
    }
    if (_headlessSubAgentsActive() || _headlessActiveShellJobs().isNotEmpty) {
      io.writeln(
        style.dim(
          '⏳ background-job drain ${headlessDrainDetachCause(drainMs: drainMs, reactionCapEnded: reactionCapEnded)} '
          'reached — detaching',
        ),
      );
    }
  }

  /// gh-1589 (I2): raises the settle→reaction fence — idempotent, called
  /// from every headless terminal path (drain wrap-up, aborted branch,
  /// error catch, the `runHeadless` finally). After this, settles do
  /// bookkeeping only.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void sealReactionRuns() {
    reactionRunsSealed = true;
  }

  /// gh-1589 (I1/REG-2): seals the session — the close boundary behind the
  /// run. Called as the LAST session-writing step of both teardown paths
  /// (`runHeadless`' finally, `teardownAfterRepl`), strictly after the
  /// usage fold and the job-board/obligations/subagent flushes (close
  /// order: drain → usage fold → seal → exit). From here on every writer
  /// observing the session appends nothing; late writes are dropped with
  /// one stderr warning per writer class. The seal is per-run state: a
  /// resume/wake opens the same file unsealed (I5).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void sealSessionForExit() {
    final session = this.session;
    if (session == null || session.isSealed) return;
    session.seal(onLateWrite: (message) => io.writeln(style.dim(message)));
  }

  /// Whether any active shell job has an unconsumed quiet-threshold
  /// crossing (gh-1459 ask #4) — the same crossing check
  /// [_steerHeadlessLiveness] applies after the wake. An instant drain
  /// wake is legitimate exactly when such a crossing waits to be
  /// consumed; with nothing to consume it is scheduler pathology (see
  /// [headlessDrainRoundSleep]). The bucket reading rides the
  /// [headlessDrainEarlyWakeToleranceMs] coherent-arrival clause
  /// (gh-2869 I2) — the same tolerance the forward sleep uses — so an
  /// OS timer waking a few ms early consumes the crossing it woke for.
  bool _headlessSteerDue(
    List<ShellJobEntry> active,
    _HeadlessDrainLiveness liveness,
  ) {
    if (liveness.quietMs <= 0) return false;
    for (final job in active) {
      if (!job.isRunning || !job.notifyOnSettle) continue;
      if (headlessLivenessBucket(
            elapsedMs: waitingClock().difference(job.startedAt).inMilliseconds,
            quietMs: liveness.quietMs,
            earlyWakeToleranceMs: headlessDrainEarlyWakeToleranceMs,
          ) >
          (liveness.consumedBucket[job.id] ?? 0)) {
        return true;
      }
    }
    return false;
  }

  /// Steers the due interim liveness notices of the active shell jobs
  /// (gh-1459 ask #4): one compact `<system-notice>` per newly-crossed
  /// quiet threshold (`job <id> running · <elapsed> elapsed · tail: …`
  /// plus the bash_job escape hatch). A crossing the model already
  /// inspected itself (a `bash_job status/output` probe — the probe
  /// generation advanced since the last consumption) is SKIPPED but
  /// still consumed: the next steer waits for the NEXT threshold, never
  /// a per-timer retry. The notices ride the same path as the settle
  /// notice — the first starts a fresh run while idle, the rest steer
  /// into it — and the caller then awaits the reaction run.
  Future<void> _steerHeadlessLiveness(
    List<ShellJobEntry> active,
    _HeadlessDrainLiveness liveness,
  ) async {
    if (liveness.quietMs <= 0) return;
    for (final job in active) {
      if (!job.isRunning || !job.notifyOnSettle) continue;
      final elapsedMs = waitingClock().difference(job.startedAt).inMilliseconds;
      final currentBucket = headlessLivenessBucket(
        elapsedMs: elapsedMs,
        quietMs: liveness.quietMs,
        earlyWakeToleranceMs: headlessDrainEarlyWakeToleranceMs,
      );
      final lastBucket = liveness.consumedBucket[job.id] ?? 0;
      if (currentBucket <= lastBucket) continue; // no new crossing
      final probed =
          job.probeGeneration !=
          (liveness.seenProbeGen[job.id] ??= job.probeGeneration);
      // The whole burst is consumed either way — exactly one steer
      // budget per threshold crossing per job, never a per-timer retry.
      liveness.consumedBucket[job.id] = currentBucket;
      liveness.seenProbeGen[job.id] = job.probeGeneration;
      // A late wake (a reaction run that outlived its windows) crosses
      // SEVERAL thresholds at once: the ticket's budget is one notice
      // PER crossing ("N crossings ⇒ exactly N notices"), so steer each
      // newly-crossed bucket separately, stamped from its OWN threshold
      // — never one collapsed steer that silently eats buckets 2..N.
      // A model probe since the last consumption suppresses the whole
      // burst instead: it was watching, not blind — the next steer
      // waits for the next uncrossed threshold.
      if (probed) continue;
      final tail = (await shellJobs.tail(job.id, maxLines: 5)).trimRight();
      for (var bucket = lastBucket + 1; bucket <= currentBucket; bucket++) {
        _steerHeadlessLivenessNotice(
          job,
          noticeElapsed: Duration(milliseconds: bucket * liveness.quietMs),
          tail: tail,
        );
      }
    }
  }

  /// Steers ONE interim liveness notice (gh-1459 ask #4): a compact
  /// `<system-notice>` (`job <id> running · <elapsed> elapsed · tail: …`
  /// plus the bash_job escape hatch), stamped from its OWN threshold.
  /// Same persistence/steering path as the settle notice
  /// (`onShellJobSettled`): the echo keeps resume matching live — the
  /// first notice starts a fresh run while idle, the rest steer into it.
  void _steerHeadlessLivenessNotice(
    ShellJobEntry job, {
    required Duration noticeElapsed,
    required String tail,
  }) {
    final message =
        '<system-notice>\n'
        'Job ${job.id} running · ${headlessLivenessElapsedText(noticeElapsed)} '
        'elapsed · tail: ${tail.isEmpty ? '(no output yet)' : tail}\n'
        'Escape hatch: bash_job output ${job.id} (inspect) / '
        'bash_job stop ${job.id} (kill). Log: ${job.logPath}\n'
        '</system-notice>';
    tuiController?.sendOutput('$message\n');
    if (isBusy) {
      agent.steer(UserMessage.text(message));
    } else if (!reactionRunsSealed) {
      // gh-1589: the fence (raised in the drain wrap-up) forbids fresh
      // runs — a liveness notice straggling past the wrap-up is dropped
      // here just like a settle notice.
      startRun(message);
    }
  }

  /// Loads prompt templates, skills, and project context files, then applies
  /// the prompt composition. Third-party (Claude/Copilot/Codex) roots are
  /// gated behind the user's consent ([AgentCliConfig.skillsAccess]); while
  /// access is not granted their presence is still detected (directory
  /// metadata only) to drive the startup consent dialog / hint.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> loadAgentContext() async {
    templates = await loadPromptTemplates(env, config.promptTemplateDirs);
    // Boot discovery + the gh-1440 freshness bookkeeping ride the same
    // `reloadSkills` every rescan uses (the boot scan records the
    // fingerprint baseline, the prompt stamp, and the boot name set).
    await reloadSkills();
    thirdPartySkillDirsPresent = await detectThirdPartySkillDirs();
    // Line mode / headless: this print is visible as-is. TUI: the terminal
    // is not ours yet — the alternate screen would wipe this line, so
    // `runTuiRepl` re-prints the hint right after the banner.
    printThirdPartySkillsDisabledHint();
    printRolesDropNotice();
    // Tolerant-parse notes for the `projectContext:` section (issue #1761
    // AC5: unknown keys are a note, never a boot failure).
    for (final note in config.projectContext?.notes ?? const <String>[]) {
      io.writeln(style.dim('[projectContext] $note'));
    }
    context = await loadProjectContextFiles(
      env,
      userFile: config.homeDir == null
          ? null
          : '${config.homeDir}/.fah/AGENTS.md',
      maxBytes: config.projectContext?.maxBytes ?? projectContextMaxBytes,
    );
    // Line mode / headless: visible as-is. TUI: the alternate screen wipes
    // this line — `runTuiRepl` re-prints the notices after the banner.
    printProjectContextNotices();
    applyPromptComposition();
    // gh-2691: the spawn-time shell-facts section lands BEFORE the first
    // turn — the probe is one memoized spawn, awaited so the very first
    // command already runs under a declared shell identity. Web/memory
    // envs without the capability compose nothing (silent, honest).
    await refreshShellFactsSection();
    // Durable facts from past sessions join the prompt asynchronously
    // (memory stores initialize lazily; recompose on arrival).
    unawaited(refreshMemorySection());
  }

  /// The roles-drop warning (issue #1552 AC4): the gh-760 boot boundary
  /// degraded the whole `roles:` config — the user must see it where they
  /// look, not only on stderr. Line mode prints here; TUI re-prints after
  /// the banner in `runTuiRepl` (the alternate screen wipes the original).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void printRolesDropNotice() {
    final notice = config.rolesDropNotice;
    if (notice != null) io.writeln(style.dim(notice));
    // gh-2602: the Copilot chain sanity warning rides the same boot
    // notice channel — a chain entry pairing a Copilot credential with a
    // non-copilot kind is served as copilot (self-healed), but the user
    // must see the one-line fix (/model re-pin) where they look. The TUI
    // re-print after the banner covers the alternate-screen wipe.
    final copilotWarning = config.modelRolesResolver?.copilotChainWarning;
    if (copilotWarning != null) io.writeln(style.dim(copilotWarning));
    // The gh-1746 retention boot note rides the same notice channel: the
    // TUI re-print after the banner covers the alternate-screen wipe.
    for (final line in retentionBootLines) {
      io.writeln(style.dim(line));
    }
  }

  /// The project-context truncation notices (issue #1761 AC2): one dim
  /// line per truncated/dropped file — silent loss of project rules is
  /// the worst failure mode of the feature. Line mode prints here; TUI
  /// re-prints after the banner (same rule as the roles-drop warning).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void printProjectContextNotices() {
    for (final line in context.notices) {
      io.writeln(style.dim(line));
    }
  }
}

/// Per-drain liveness bookkeeping for gh-1459 ask #4: the quiet cadence
/// knob plus, per job, the last quiet bucket consumed (steered or
/// skipped) and the probe generation seen at that consumption.
/// Generation counters, not timestamps — the comparison stays valid
/// under a fake DateTime test clock.
final class _HeadlessDrainLiveness {
  _HeadlessDrainLiveness(this.quietMs);

  /// `headless.shellJobQuietMs`; `0` disables the interim steers.
  final int quietMs;
  final consumedBucket = <String, int>{};
  final seenProbeGen = <String, int>{};

  /// The next drain wake bound: [deadline] pulled earlier by the next
  /// liveness threshold of any active shell job, so a due notice fires
  /// on cadence even while the job keeps running. Pure time arithmetic
  /// on the waiting clock — unit-tested through the drain ITs.
  Duration wakeIn(List<ShellJobEntry> active, DateTime now, DateTime deadline) {
    var wake = deadline.difference(now);
    if (quietMs <= 0 || active.isEmpty) return wake;
    for (final job in active) {
      final bucket = (consumedBucket[job.id] ?? 0) + 1;
      final due = job.startedAt.add(Duration(milliseconds: quietMs * bucket));
      final d = due.difference(now);
      if (d < wake) wake = d;
    }
    return wake;
  }
}
