library;

import 'dart:async';

import '../context.dart';
import '../agent/agent_loop_events.dart';
import '../cancel_token.dart';
import 'hep.dart';
import 'stream_json.dart';
import '../types.dart';
import 'agent_cli.dart';

/// gh-1603: the explicit headless marker for a run that settled WITHOUT a
/// final answer (an unrecoverable empty completion after the nudge budget).
/// Written to the diagnostics channel next to a non-zero exit so the bench
/// adapter can classify "ended mid-task" instead of recording a clean
/// completion.
const String headlessIncompleteMarker = '__FA_INCOMPLETE';

extension AgentCliRunOrchestration on AgentCli {
  /// Runs the REPL until `/exit` or the input stream closes.
  Future<void> run() async {
    // gh-2632: the leg's wall clock starts at the REPL boot — the exit
    // line's duration clause spans the whole interactive run.
    runUsage.markStart(waitingClock());
    await cubeBootRestore();
    await requireLeaseClaim();
    await loadAgentContext();
    // Persisted model cache (stale-while-revalidate): the /model picker
    // serves the last fetched lists instantly at boot; the live refresh
    // revalidates on the first menu open (stale entries) — no boot HTTP.
    await loadPersistedModelCache();
    // gh-2764 two-phase open: the load defers its resume cap — the
    // claim below happens BEFORE any owner effect.
    session = await initializeSession(deferResumeCap: true);
    // Ownership lease (#428): claim before anything can drive — a live
    // lease flips this boot into viewer mode (no takeover exists).
    await requireLeaseClaim();
    // gh-2764 (AC1, review round 2): EVERYTHING below the claim is
    // owner-only. Plugin session-ready hooks and the job-manifest
    // reconcile (a `running.json` lock + rewrite, orphan reaping, log
    // pruning) never run for a viewer/blocked open — they mutate
    // owner-side state of a session this process will not drive.
    if (viewer == null) {
      notifyPluginSessionReady();
      // Restart honesty (issue #450): jobs in the manifest were left
      // running by the previous run — count them, then take the file
      // over. gh-2413: AFTER the session opens — the reconcile adopts
      // only this session's owner-tagged entries, so it needs the
      // session id.
      await waiting.captureLostJobs();
    }
    // gh-2764 (AC1): the deferred resume cap is an OWNER effect — it
    // runs now, after the claim, and never for a viewer. The restore
    // model binding record (gh-2889) is the same kind of owner effect
    // and lands first (the resume's record order).
    await commitRestoredModelChangeIfOwner();
    await capResumedContextIfOwner();
    // gh-1241: NO segment marker here — an idle owner boot must add zero
    // session bytes (issue #428 invariant); the marker lands lazily at the
    // first drive ([runPrompt]) instead.
    // Sleep prevention (#325/#326): only the EXPLICIT session hold
    // acquires here — the default per-run hold acquires at every run
    // start instead, so an idle agent never pins the machine awake.
    await acquirePowerAssertions();
    // Session scope (tools.yaml next to the session file) is live now.
    unawaited(AgentCliTools(this).rebuildToolAvailability());
    syncMailboxPrefix();
    // Boot marker: every wedge post-mortem starts with "which BUILD held
    // the busy row?" — parallel fa processes share this log, so name the
    // version next to the session id before any lifecycle line.
    await logBootLine();
    wireTransientRetryNotice();
    wireCopilotProviderCard();
    wireDeliverySloNotice();
    wireDeliverableDurabilityLog();
    wireImageDropNotice();
    wirePayloadStallAdvice();
    wireOperativePinNotice();
    onUnknownFinishReason = (reason) =>
        logDiagnostic('unknown finish_reason sid=$logSid reason=$reason');
    livePresence = await registerLivePresence();
    // Phase 3a: rehydrate the subagent registry from the resumed session's
    // `subagent_registry` records — agents of this session are visible again
    // (across restarts AND across instances sharing the session repo).
    // AWAITED (issue #332): zombie queued/running rows are settled to
    // terminal BEFORE the first prompt can spawn children — a fire-and-
    // forget load let a same-id first spawn race it (the snapshot copy
    // would clobber the live row). [SubagentManager.rehydrate] also skips
    // ids already registered by this process, so the race stays closed.
    await subagentManager.rehydrate();
    // gh-1956 AC6: kick the durable-artifact restore so an early
    // parent-side agent:// resolution already sees the re-seeded store
    // (the capture also restores lazily before any delivery decision).
    unawaited(taskConfig.executor.ensureDeliverablesRestored());
    // Phase 2: session-start maintenance trigger — fire-and-forget when the
    // last run is >24h old; never blocks the first turn.
    unawaited(
      memory.maintenanceDue().then((due) async {
        if (due) await memory.maintain();
      }),
    );
    // Due scheduled messages (schedule_message): re-arm any pending records
    // from previous runs — restart-survivable reminders.
    unawaited(scheduledMessages.start());
    // herdr pane state (issue #1481): the boot report — the pane never sits
    // `unknown` before the first turn. No-op outside herdr.
    herdrBootIdle();
    final interruptSub = io.interrupts.listen((_) {
      if (isBusy) {
        // Line-mode abort marker: the settle path uses it to DROP the
        // leftover steering loudly instead of re-running it (the TUI sets
        // the same flag in its onInterrupt and resets it in its submit
        // finally).
        abortRequested = true;
        abortRunOrCompaction();
      } else if (activeCompactionAbort != null) {
        // Compaction-ONLY interrupt (issue #1085 round-2 review): a bare
        // /compact or post-run compaction runs outside the run bracket —
        // Ctrl+C stops the compaction while the SESSION stays alive. No
        // run-abort markers here: the sticky abort belt would otherwise
        // insta-abort the next prompt and kill the REPL.
        activeCompactionAbort?.cancel('interrupted by user');
      }
    });
    final taskSub = taskConfig.jobManager.completions.listen(
      onTaskJobCompleted,
    );
    // Subagent status board (gh-1415): every registry event refreshes the
    // TUI's live rows (spawn → row appears; settle → flash + collapse).
    subagentBoardSub = subagentManager.events.listen(
      (_) => subagentBoard.refresh(),
    );
    hubEnsureEventSubs();
    final inboxTimer = startInboxWatcher();
    try {
      if (useTui) {
        // The TUI prints the banner itself into its output history (buffered
        // by the controller until the program's event loop is listening).
        await runTuiRepl();
      } else {
        await runLineRepl();
      }
    } finally {
      await teardownAfterRepl(interruptSub, taskSub, inboxTimer);
    }
    await printSessionResumeHint();
  }

  /// Runs a single non-interactive prompt (headless mode: `fah "<prompt>"`)
  /// and returns the process exit code: 0 on success, 1 when the run ends
  /// with a provider error, 130 when aborted (Ctrl-C via [CliIO.interrupts]).
  /// Tool errors the agent recovers from still exit 0 — the exit code
  /// reflects the run's terminal state, like claude/pi.
  ///
  /// Unlike [run] there is no banner, no input prompt, no slash-command
  /// handling, and no steering; the session persists exactly like a REPL
  /// turn (including auto-compaction). The host's [CliIO] should be
  /// non-interactive and route [CliIO.writeln] diagnostics to stderr so
  /// [CliIO.write] (the assistant text) is the only stdout content.
  Future<int> runHeadless(
    String prompt, {
    List<ImageContent> images = const [],
    HepWriter? hep,
    bool waitForJobs = false,
    StreamJsonWriter? streamJson,
  }) async {
    // gh-2632: the leg's wall clock starts here — the exit line's
    // duration clause spans the whole headless run (abort paths
    // included).
    runUsage.markStart(waitingClock());
    // `this.hep` — the `hep` parameter shadows the field; the
    // pre-partless body stored the writer on the CLI (`_hep = hep`), so
    // the field write must be qualified or every HEP emission stays
    // silent for the whole headless run.
    this.hep = hep;
    // gh-1589 (review): the settle→reaction fence is per-RUN state (I5 —
    // the same per-run semantics as the seal). Reset it at entry, before
    // the prompt drive, so a second runHeadless on this instance (a
    // wake/continuation loop, a test harness reusing one CLI) starts
    // unsealed: a fence inherited from the previous run's wrap-up would
    // drop this run's mid-drain settles to bookkeeping only, silently.
    reactionRunsSealed = false;
    // The [net] retry voice reaches headless too (issue #1121): the bench
    // runs `fa -p`, and retries that stayed silent there made a
    // connect-stall death indistinguishable from a no-retry one in the
    // trial artifacts.
    wireTransientRetryNotice();
    wireCopilotProviderCard();
    // Cube cache restore, mirroring [run]'s boot (the headless run sees the
    // same cached trees a REPL session would).
    await cubeBootRestore();
    // gh-2764 two-phase open: the load defers its resume cap — the
    // headless gate below decides drive/viewer/refuse BEFORE any owner
    // effect.
    session = await initializeSession(deferResumeCap: true);
    // Ownership lease (#428, E7): a headless run NEVER spawns a second
    // writer over a live lease — it refuses with the banner (exit 3) so
    // wake loops reopen interactively instead of fighting the owner.
    final leaseExit = await resolveHeadlessLeaseGate();
    if (leaseExit != null) return leaseExit;
    // gh-2764 (AC1, review round 2): the blocked (exit 3) and refused
    // (exit 4) arms return above — everything below is owner-only.
    // Plugin session-ready hooks and the job-manifest reconcile never
    // run for a run this process will not drive.
    notifyPluginSessionReady();
    // Restart honesty (issue #450): detached jobs from the previous run.
    await waiting.captureLostJobs();
    // gh-2764 (AC1): the owner cap runs after the claim, never for a
    // blocked (exit 3) run. The deferred restore model_change record
    // (gh-2889) lands first, before the cap's compaction records.
    await commitRestoredModelChangeIfOwner();
    await capResumedContextIfOwner();
    // Headless has no REPL mailbox sync; project this session explicitly.
    await startNetworkPresenceFor(this);
    // gh-1241: the owner opens a usage segment (viewer never appends).
    await markUsageSegmentStart();
    // HEP (issue #155) + stream-json (issue #695) headers: the FIRST
    // stdout line of each structured mode, written the moment the
    // session id exists — before any event can race them.
    await writeHeadlessEventHeaders(hep: hep, streamJson: streamJson);
    // Issue #332: rehydrate/settle the subagent registry exactly like the
    // interactive [run] boot. A headless run (a wake run, a restart) used
    // to start from an EMPTY registry, so zombie 'running' rows from the
    // previous process were never settled here AND the headless run's
    // first spawn persisted a snapshot that REPLACED the old rows. Awaited
    // before the prompt: any spawn the run triggers must see the loaded
    // registry instead of racing it.
    await subagentManager.rehydrate();
    // gh-1956 AC6: same durable-artifact restore kick as the interactive
    // boot — a headless run may resolve a resumed spill immediately.
    unawaited(taskConfig.executor.ensureDeliverablesRestored());
    // Session scope (tools.yaml next to the session file) is live now.
    unawaited(AgentCliTools(this).rebuildToolAvailability());
    // Transient retry voice (issue #1168 review): the interactive boot
    // wires it in [run]; headless - wake runs, `fa -p`, restarts - needs
    // the same `[net]` line, or a multi-second retry pause is silent
    // exactly where nobody watches a TUI.
    wireTransientRetryNotice();
    wireCopilotProviderCard();
    // Sleep prevention (#325/#326) — headless wraps exactly ONE run, so
    // both holds bracket it the same way: session-held acquires on the
    // session open, per-run on the run start (the prompt below).
    await acquirePowerAssertions();
    runPowerAssertionsStarted();
    // Warm the endpoint metadata (model list, dial features, reported
    // limits) BEFORE the first turn; failures are silent.
    await warmModelCacheQuietly();
    // The interrupt listener MUST be registered BEFORE the pre-flight
    // compaction (issue #1085 round-4 review): that window runs with no
    // run bracket, and a listener registered after it made Ctrl+C there
    // uncancellable for the whole 15-30 min pass.
    final interruptSub = io.interrupts.listen((_) {
      // Headless has no run bracket for pre-flight (`_runStarting` stays
      // false): a live run aborts; a bare compaction window (pre-flight,
      // post-run) is cancelled ALONE (issue #1085 round-2 review) — the
      // turn then proceeds and fails loudly over-window if it must,
      // instead of the session dying on a fake abort.
      if (isBusy) {
        abortRunOrCompaction();
      } else if (activeCompactionAbort != null) {
        activeCompactionAbort?.cancel('interrupted by user');
      }
    });
    final taskSub = taskConfig.jobManager.completions.listen(
      onTaskJobCompleted,
    );
    final hepSub = hep == null ? null : agent.subscribe(hep.handleEvent);
    // Stream-json subscription (issue #695): like the HEP writer, the
    // stream writer sees every agent event; its encoder drops the
    // fa-native ones. Unsubscribed in the finally below so a failed run
    // never leaks the listener into the next one.
    final streamJsonSub = streamJson == null
        ? null
        : agent.subscribe(streamJson.handleEvent);
    // Terminal-outcome capture (issue #413): the visible transcript is
    // REBUILT by post-run compaction (checkpoint records replace the
    // assistant turns entirely), so the exit code cannot be derived from
    // `state.messages` — the last completed turn's stop reason is taken
    // from the turn events as they fire, before any folding.
    StopReason? terminalStopReason;
    // gh-1603: set inside the guarded section right after the settle (the
    // probe must run before post-run compaction folds the transcript).
    var endedOnEmptyCompletion = false;
    final turnSub = agent.subscribe((event, _) {
      if (event is TurnEndEvent) {
        terminalStopReason = event.message.stopReason;
      }
    });
    headlessMode = true;
    // gh-1603: unattended runs get a wider empty-reply nudge budget than
    // the REPL's one-shot (#1085 M2b) — the session may end only after
    // `1 + headlessEmptyReplyNudges` consecutive unrecoverable empties.
    emptyReplyNudgesLeft = config.headlessEmptyReplyNudges;
    try {
      // The same pre-flight compaction guard as the REPL's [runPrompt]:
      // a resumed session already over the threshold must compact BEFORE
      // the first request, or it goes out over-window and gets rejected.
      // Inside the guarded section (issue #1085 round-4): the listener
      // above is already live for it. gh-1929: a cancel HERE — the
      // pre-flight window, the prompt never sent — exits with the
      // CANCELLED semantics (130, the aborted-run code) and the neutral
      // dim receipt; a cancel DURING the run (in-flight relief, settle
      // funnel) keeps its loud abort via the error line + exit 1 below
      // (the pinned mid-run contract).
      try {
        await maybeAutoCompact();
      } on CancelledException {
        sealReactionRuns();
        renderUserCancel('submission cancelled');
        return 130;
      }
      if (images.isEmpty) {
        await agent.prompt(redactUserText(prompt));
      } else {
        // --attach (issue #155): the files ride the first user message as
        // image content blocks next to the (redacted) prompt text.
        await agent.promptMessage(
          UserMessage(
            content: [
              TextContent(text: redactUserText(prompt)),
              ...images,
            ],
            timestamp: DateTime.now(),
          ),
        );
      }
      // Settle the finished turn exactly like the REPL's [runPrompt]
      // (issue #413): the over-window guard's one-shot compaction +
      // continuation used to be REPL-only, so a headless run that
      // exhausted the window mid-task abandoned it and exited — the
      // freed window was never used.
      final lastMessage = agent.state.messages.lastOrNull;
      armRepetitionFailureFrom(lastMessage);
      final finished = await settleAfterPrompt(
        lastMessage,
        isAutoContinue: false,
      );
      // gh-1603: captured BEFORE [afterRun] — post-run compaction folds
      // assistant turns out of the visible transcript (issue #413), so the
      // last-message probe is only valid here. A run that still settles on
      // an empty completion after the nudge budget is an UNFINISHED session
      // (no final answer was produced); error/aborted terminals keep their
      // own exit codes below.
      endedOnEmptyCompletion = settledOnEmptyCompletion();
      // Awaits any in-flight TTSR retry chain, persists the messages, and
      // auto-compacts — the same end-of-turn sequence as a REPL run. The
      // continuation paths recurse through [runPrompt], which finalizes
      // with its own [afterRun]; only a normally-finished turn does.
      if (finished) await afterRun();
      // gh-1455: an aborted turn is a deliberate run shutdown (a signal,
      // harness teardown, or the watchdog) — headless fa must EXIT
      // promptly, not drain job-reaction rounds or stand at the waiter
      // ceiling. Jobs own their lifecycle: they keep running, and the
      // honest detach summary says so. gh-1589: the settle fence goes up
      // here too — the run is exiting, settles do bookkeeping only.
      if (terminalStopReason == StopReason.aborted) {
        sealReactionRuns();
        await waiting.printHeadlessDetachSummary();
      } else {
        await awaitHeadlessBackgroundJobs();
        // Visible waiting (issue #450): stay for the waiters when opted in,
        // otherwise print the honest detach summary before exiting.
        await waiting.waitForJobsOrSummarize(waitForJobs: waitForJobs);
        // gh-2507: compact on exit — after the drain (settle-driven
        // reaction turns may still have grown the transcript), before the
        // finally below seals the session. One bounded pass, floor-gated,
        // best-effort; see [AgentCliExitCompaction].
        await compactOnHeadlessExit();
      }
    } catch (error) {
      // gh-1589: the run is over — settles from here do bookkeeping only
      // (the finally below still seals the file).
      sealReactionRuns();
      renderRunModelError('$error');
      return 1;
    } finally {
      await stopNetworkPresenceFor(this);
      headlessMode = false;
      autoFoldCount = 0;
      // gh-1589: the fence is up before the flushes — a settle racing the
      // wrap-up must not start a run whose writes would fight the close
      // sequence.
      sealReactionRuns();
      turnSub();
      await releasePowerAssertions();
      await cubeCacheSaveQuietly();
      await interruptSub.cancel();
      await taskSub.cancel();
      hepSub?.call();
      streamJsonSub?.call();
      // gh-1241: close the usage segment — fold the chain, write
      // usage.json, log the `fa-tokens:` line (a kill mid-segment loses
      // nothing: the fold rebuilds from the chain on the next close).
      // gh-1292: mirror that line onto the diagnostics channel (stderr
      // on this headless leg) — the diag file dies with the runner, and
      // the token reporter greps the captured run log. Stdout stays the
      // pipeable prose stream (issue #774 AC3).
      await flushUsageLedger(mirrorTokensLineToRunLog: true);
      // gh-2632: the leg-economics exit line — prints on the success,
      // error and abort (130/CancelToken) paths alike, right after the
      // usage fold, before the session seal.
      printRunUsageLine();
      // gh-1590: land a coalesced job-board snapshot and disarm the
      // throttle's trailing leg — a headless exit must not leave a
      // pending Timer holding the isolate, nor a final board state
      // missing from the ledger. The obligations ledger and the
      // subagent registry flush the same way.
      await flushJobBoardPersist();
      await flushObligationsLedger();
      await subagentManager.flushPersist();
      // gh-2097: drain the diagnostic-append chain — a headless exit
      // must not leave compaction pass lines in flight.
      await flushDiagnosticLog();
      // gh-2764 review (CI PTY ACH.3): a graceful headless exit releases
      // OUR lease exactly like the interactive teardown (#428) — the
      // leaked sidecar reads LIVE for staleAfter (~15s), so an immediate
      // `fa --session <id>` resume (herdr's wake loop) was refused with
      // the banner (exit 3) instead of re-claiming.
      await releaseSessionLease();
      // gh-1589: the seal is the LAST session action of the run — every
      // deliberate flush has landed, and any straggler write from here
      // (a late settle's registry snapshot, a lost usage record) is
      // dropped with one stderr warning per writer class.
      sealSessionForExit();
      // gh-2721 review: the headless exit — including the connector's own
      // relaunch/wake runs — mirrors the learned name into the listing
      // index exactly like the interactive teardown. The seal above moved
      // the file, so the mirror refreshes the listing first; otherwise the
      // stale quick-probe fallback this PR fixes survives wake runs.
      await mirrorSessionNameToIndex();
    }
    // gh-1603: the exit-code policy lives in the part-file extension — an
    // unfinished session prints the explicit marker and exits 1; error/
    // aborted terminals keep their own codes.
    return headlessExitCode(
      endedOnEmptyCompletion: endedOnEmptyCompletion,
      terminalStopReason: terminalStopReason,
    );
  }
}
