/// `fa wire-serve` boot (issue #1103): heads the agent stack WITHOUT any
/// REPL/TUI and hands a pure [WireServeServer] to the transport loop in
/// [serve] (NDJSON-stdio or loopback WebSocket — both live in `bin/`).
///
/// Boot mirrors [run]'s session machinery (lease, presence, subagent
/// rehydrate, job watcher) minus everything interactive; teardown mirrors
/// [teardownAfterRepl] so the session JSONL persists exactly as a REPL
/// session would and stays resumable via `fa --session`. Host-interaction
/// surfaces (approval prompt, `ask`, `request_secret`) are re-wired onto
/// the wire protocol: the silent [CliIO] is non-interactive, so the
/// constructor's null callbacks are REPLACED here — a host that cannot
/// answer must never silently deny a critical-pattern call.
///
/// A facade library importing `agent_cli.dart`, so the extension reaches
/// the class's public/@internal surface with no other change.
library;

import 'dart:async';

import '../tools/ask_tool.dart';
import '../tools/request_secret_tool.dart';
import '../wire/wire_serve.dart';

import '../session/attach/session_lease.dart';

import 'agent_cli.dart';
import 'tui_theme.dart';

extension WireServeBoot on AgentCli {
  /// Runs the wire-serve loop until [serve] completes (stdin EOF, SIGTERM
  /// handling, or a fatal transport error — the transport decides). An
  /// in-flight run is aborted and given a bounded settle window first;
  /// the transcript persists, then normal teardown runs. Returns the
  /// process exit code (0; 3 when an ownership lease blocks the boot).
  /// [onReady] fires after the boot (and its lease gate) succeeded but
  /// before the transport starts — the WS host prints its one stdout
  /// startup line there, so a parent never reads a startup line for a
  /// serve that refuses to boot. Decomposed into one-decision helpers —
  /// each stays at cyclomatic 3 or under, the CRAP ratchet floor for
  /// code CI cannot cover (the CRAP lcov excludes integration tests,
  /// and only an integration run can drive this boot).
  Future<int> runWireServe({
    required Future<void> Function(WireServeServer server) serve,
    void Function(String line)? onDiagnostic,
    void Function()? onReady,
  }) async {
    final server = _wireServeServer(onDiagnostic);
    _wireHostInteraction(server);
    final pumpSub = _wirePump(server);
    final runtime = await _wireServeBoot(pumpSub);
    if (runtime == null) {
      return 3;
    }
    onReady?.call();
    try {
      await serve(server);
    } finally {
      await _wireServeTeardown(server, pumpSub, runtime);
    }
    return 0;
  }

  /// The pure protocol server over this CLI's agent seams.
  WireServeServer _wireServeServer(void Function(String line)? onDiagnostic) =>
      WireServeServer(
        runPrompt: runPrompt,
        steer: steerResolved,
        abort: _abortIfBusy,
        isBusy: () => isBusy,
        onLog: onDiagnostic,
        redactionPipeline: config.redactionPipeline,
      );

  /// Host-interaction over the wire (E1): the same three surfaces the
  /// TUI wires, driven by protocol frames instead of a terminal.
  void _wireHostInteraction(WireServeServer server) {
    approval.prompt = server.approvalPrompt;
    toolRegistry.unregister('ask');
    toolRegistry.register(askTool(callback: server.answerAsk));
    toolRegistry.unregister('request_secret');
    toolRegistry.register(requestSecretTool(callback: server.answerSecret));
    agent.state.tools = toolRegistry.tools;
  }

  /// Every agent event becomes a wire frame; unknown-to-v1 kinds ride
  /// the passthrough. The CLI's own listener stays attached but writes
  /// through the silent io — nothing TUI-shaped can reach the stream.
  void Function() _wirePump(WireServeServer server) =>
      agent.subscribe((event, cancelToken) => server.handleAgentEvent(event));

  /// The boot sequence up to (and including) the ownership-lease gate:
  /// returns the live subscriptions the teardown needs, or null when a
  /// live lease blocks the serve (#428) — a wire-serve NEVER spawns a
  /// second writer, it refuses with the banner, exit 3.
  Future<_WireServeRuntime?> _wireServeBoot(void Function() pumpSub) async {
    // gh-2632: the serve leg's wall clock starts at the boot.
    runUsage.markStart(waitingClock());
    await cubeBootRestore();
    // gh-2764 two-phase open: the load defers its resume cap — the
    // claim below decides serve/viewer/refuse BEFORE any owner effect.
    session = await initializeSession(deferResumeCap: true);
    final claim = await claimSessionLeaseHeadless();
    switch (claim) {
      case HeadlessLeaseClaimAcquired():
        // gh-2764 (AC1, review round 2): owner-only boot work lives in
        // the acquired arm ONLY — the blocked/refused arms never fire
        // plugin hooks nor take the shared job manifest over.
        notifyPluginSessionReady();
        // Restart honesty (issue #450) — after the session opens so the
        // gh-2413 owner filter knows which entries are this session's.
        await waiting.captureLostJobs();
        // gh-2764 (AC1): the owner cap runs after the claim. The
        // deferred restore model_change record (gh-2889) lands first.
        await commitRestoredModelChangeIfOwner();
        await capResumedContextIfOwner();
        break;
      case HeadlessLeaseClaimBlocked(:final lease, :final sessionPath):
        io.writeln(
          viewerBannerText(lease, stale: false, sessionPath: sessionPath),
        );
        pumpSub();
        return null;
      case HeadlessLeaseClaimRefused(:final reason):
        // #2138: the store cannot prove the session free on an
        // enforceable backend — the serve refuses loudly, never an
        // unleased drive.
        io.writeln(
          tuiError(
            'lease: cannot prove this session is free (${reason.name}) — '
            'refusing to serve',
          ),
        );
        pumpSub();
        return null;
    }
    await startNetworkPresenceFor(this);
    // gh-1241: NO eager marker — a serve boot that never serves a turn
    // must leave the chain byte-untouched (same invariant as the REPL);
    // the segment opens lazily at the first wire-driven [runPrompt].
    await subagentManager.rehydrate();
    unawaited(AgentCliTools(this).rebuildToolAvailability());
    await acquirePowerAssertions();
    runPowerAssertionsStarted();
    await warmModelCacheQuietly();
    await maybeAutoCompact();
    headlessMode = true;
    logDiagnostic('fa wire-serve boot sid=$logSid version=$version');
    final interruptSub = io.interrupts.listen((_) => _abortIfBusy());
    final taskSub = taskConfig.jobManager.completions.listen(
      onTaskJobCompleted,
    );
    hubEnsureEventSubs();
    final inboxTimer = startInboxWatcher();
    return (
      interruptSub: interruptSub,
      taskSub: taskSub,
      inboxTimer: inboxTimer,
    );
  }

  /// Graceful: an in-flight run gets abort + a bounded settle (a wedged
  /// provider cannot hold the exit), then the normal persist — the
  /// session JSONL lands exactly as a REPL session's would. The pure
  /// server's [WireServeServer.shutdown] resolves every still-pending
  /// approval/ask/secret with its safe refusal first (review #1113 r2).
  Future<void> _wireServeTeardown(
    WireServeServer server,
    void Function() pumpSub,
    _WireServeRuntime runtime,
  ) async {
    await server.shutdown();
    _abortIfBusy();
    await settled.timeout(const Duration(seconds: 10), onTimeout: () {});
    await afterRun();
    pumpSub();
    await teardownAfterRepl(
      runtime.interruptSub,
      runtime.taskSub,
      runtime.inboxTimer,
    );
  }

  /// Aborts the in-flight run, if any (bounded settle happens outside).
  void _abortIfBusy() {
    if (isBusy) {
      abortRequested = true;
      agent.abort();
    }
  }
}

/// The live subscriptions a wire-serve boot hands its teardown.
typedef _WireServeRuntime = ({
  StreamSubscription<dynamic> interruptSub,
  StreamSubscription<dynamic> taskSub,
  Timer inboxTimer,
});
