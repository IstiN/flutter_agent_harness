// The agents-hub driver (issue #277): owns the projection, pushes overlay
// content into the TUI, subscribes to the live subagent/task events, and
// renders the background-task blocks + deferred (btw) panels into the
// transcript. Split out of `agent_cli.dart` to keep it under the repo's
// 2800-line size gate. A facade library importing `agent_cli.dart`, so the
// extension sees the class's public/@internal surface with no visibility
// change.
library;

import 'dart:async';
import 'dart:convert';

import 'package:meta/meta.dart';

import '../messaging/agent_message.dart';
import '../messaging/messaging_repository.dart';
import '../session/session_record.dart';
import '../task/subagent.dart';
import '../task/task.dart';
import '../tools/shell_jobs.dart';
import 'agent_hub_panel.dart';
import 'agent_hub_projection.dart';
import 'agent_hub_tui.dart';
import 'agent_hub_view.dart';
import 'shell_job_board.dart';
import 'trajectory_tui.dart';
// The interactive dart_tui REPL is VM-only (raw terminal + FFI); web builds
// of the root library get a no-op stub with the same host-facing API.
import 'fa_tui_stub.dart' if (dart.library.io) 'fa_tui.dart';

import 'agent_cli.dart';

typedef ListHubFooterPair = (List<HubRow>, HubFooter);
typedef ListBoolPair = (List<String>, bool);

/// The transcript live-follow re-push cadence while a subject is running.
const Duration _hubFollowInterval = Duration(milliseconds: 500);

extension AgentCliHubDriver on AgentCli {
  // ----------------------------------------------------------------------
  // Tree / overlay
  // ----------------------------------------------------------------------

  /// The live fleet snapshot upserted into [hubProjection]: main first,
  /// then every retained subagent handle.
  void _hubUpsertFleet() {
    final now = DateTime.now();
    hubProjection.upsert(_hubMainAgent(now));
    for (final handle in subagentManager.handles) {
      hubProjection.upsert(_hubSubagentAgent(handle, now: now));
    }
    // Stale-agent eviction: a terminal agent idle >1h leaves the tree.
    hubProjection.evictStale();
  }

  /// The always-present main agent row from the live usage counters.
  HubAgent _hubMainAgent(DateTime now) {
    final usageNow = usage.total;
    return HubAgent(
      id: 'main',
      name: 'main',
      agentType: 'orchestrator',
      status: isBusy ? HubStatus.running : HubStatus.waiting,
      startedAt: hubMainStartedAt,
      lastActivity: now,
      isMain: true,
      tokens: usageNow.totalTokens,
      requests: usage.turns,
      costUsd: usageNow.cost.total > 0 ? usageNow.cost.total : null,
    );
  }

  /// One [HubAgent] from a live [SubagentHandle] (metrics where reported).
  HubAgent _hubSubagentAgent(SubagentHandle handle, {required DateTime now}) {
    return HubAgent(
      id: handle.id,
      name: handle.name,
      agentType: handle.agentType,
      status: switch (handle.status) {
        SubagentStatus.queued => HubStatus.queued,
        SubagentStatus.running => HubStatus.running,
        SubagentStatus.idle => HubStatus.waiting,
        SubagentStatus.completed => HubStatus.done,
        SubagentStatus.failed => HubStatus.failed,
        SubagentStatus.aborted => HubStatus.aborted,
      },
      startedAt: DateTime.tryParse(handle.createdAt) ?? now,
      lastActivity: DateTime.tryParse(handle.lastActivity) ?? now,
      parentId: 'main',
      tokens: handle.tokens > 0 ? handle.tokens : null,
      requests: handle.requests > 0 ? handle.requests : null,
    );
  }

  /// Rebuilds and pushes the tree-mode overlay. No-op when the TUI is not
  /// attached (line mode renders the same rows via the bare `/agents`
  /// fallback) — unless [target] overrides the destination (test seam).
  /// [refreshOnly] (issue #382): event-driven refreshes pass it so a
  /// closed overlay stays closed — only a user action (`/agents`, the
  /// tree's `back`) may open the hub.
  void _pushHubTree({FaTuiController? target, bool refreshOnly = false}) {
    final controller = target ?? tuiController;
    if (controller == null) return;
    _hubUpsertFleet();
    final rows = hubProjection.rows();
    controller.pushHub(
      FaHubState.tree(
        rows: [
          for (final row in rows)
            HubLine(
              hubAgentRow(row, mailCount: hubMailCounts[row.agent.id]),
              key: row.agent.id,
            ),
        ],
        footer: hubFooterLine(hubProjection.footer()),
      ),
      refreshOnly: refreshOnly,
    );
    unawaited(_refreshHubMailCounts());
  }

  /// Per-agent pending-inbox counts backing the tree's `mail:N` markers.
  /// State ([hubMailCounts]) lives on [AgentCli] — this extension can't
  /// hold instance fields; see the class field docs for the async/sync
  /// split.
  Future<void> _refreshHubMailCounts() async {
    if (hubMailRefreshInFlight) return;
    hubMailRefreshInFlight = true;
    try {
      final ids = [
        subagentManager.selfId,
        for (final handle in subagentManager.handles) handle.id,
      ];
      var changed = false;
      for (final id in ids) {
        final count = await subagentManager.pendingInboxCount(id);
        if (hubMailCounts[id] != count) {
          hubMailCounts[id] = count;
          changed = true;
        }
      }
      if (changed) _pushHubTree(refreshOnly: true);
    } finally {
      hubMailRefreshInFlight = false;
    }
  }

  /// Test seam: pushes the tree overlay into [controller] — the same
  /// `_pushHubTree` assembly the TUI-attached `/agents` runs — so driver
  /// tests can cover it without a PTY model loop.
  @visibleForTesting
  void pushHubTreeForTest(FaTuiController controller) =>
      _pushHubTree(target: controller);

  /// Test seam: the live fleet snapshot + aggregates the tree overlay
  /// renders from (the same upsert + rows assembly as `_pushHubTree`).
  @visibleForTesting
  ListHubFooterPair hubTreeForTest() {
    _hubUpsertFleet();
    final rows = hubProjection.rows();
    return (rows, hubProjection.footer());
  }

  /// Test seam: refreshes the pending-inbox counts (the async half of the
  /// `mail:N` markers) and returns the snapshot the tree rows render with.
  @visibleForTesting
  Future<Map<String, int>> hubMailCountsForTest() async {
    await _refreshHubMailCounts();
    return Map.of(hubMailCounts);
  }

  /// Test seam: the transcript push for [id] (the overlay's enter target).
  @visibleForTesting
  Future<ListBoolPair> hubTranscriptForTest(String id) =>
      _hubTranscriptLines(id, 80);

  /// Test seam: the overlay action router (enter / back / close) the TUI
  /// routes its hub keys onto.
  @visibleForTesting
  Future<void> hubActionForTest(String action, String? key) =>
      onHubAction(action, key);

  /// Opens the hub overlay (`/agents` bare in the TUI). Line mode keeps
  /// the Variant-B picker (no full-screen surface to render into).
  Future<void> openAgentsHubOverlay() async {
    hubEnsureEventSubs();
    if (tuiController == null) {
      await agentsTreePanel();
      return;
    }
    _pushHubTree();
  }

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> onHubAction(String action, String? key) async {
    switch (action) {
      case 'enter':
        await _hubEnterTranscript(key);
      case 'back':
        _hubCloseTranscript();
        _pushHubTree();
      case 'close':
        _hubCloseTranscript();
    }
  }

  /// `enter` on a tree row: drill into that agent's transcript.
  Future<void> _hubEnterTranscript(String? key) async {
    if (key == null || key.isEmpty) return;
    await _pushHubTranscript(key);
  }

  /// Leaves transcript mode: the live-follow timer stops first.
  void _hubCloseTranscript() {
    _armHubFollow(null, running: false);
    hubTranscriptId = null;
  }

  /// Pushes [id]'s transcript (main = the session ledger, a child = its
  /// JSONL) into the overlay, and arms the live-follow re-push timer while
  /// the subject is running. Every caller refreshes an overlay the user
  /// already opened (enter from the tree, live-follow tick, event
  /// refresh), so the push is always refresh-only and can never force the
  /// hub open over the chat (issue #382).
  Future<void> _pushHubTranscript(String id) async {
    final controller = tuiController;
    if (controller == null) return;
    // Claim the slot BEFORE the (async) read: a user close landing
    // mid-read nulls it and the bail below drops this push instead of
    // resurrecting the follow state over a closed overlay.
    hubTranscriptId = id;
    final (lines, running) = await _hubTranscriptLines(
      id,
      controller.termWidth,
    );
    controller.pushHub(
      FaHubState.transcript(agentId: id, lines: lines, running: running),
      refreshOnly: true,
    );
    _armHubFollow(id, running: running);
  }

  /// The overlay content for [id]: rendered transcript lines plus the
  /// subject's live flag (main = the session ledger, a child = its JSONL).
  Future<ListBoolPair> _hubTranscriptLines(String id, int width) {
    if (id == 'main') {
      return _hubMainTranscriptLines(width);
    }
    return _hubChildTranscriptLines(id, width);
  }

  Future<ListBoolPair> _hubMainTranscriptLines(int width) async {
    final records = await session?.getEntries() ?? const [];
    return (
      _renderedTranscript(records, width, empty: '(no transcript yet)'),
      isBusy,
    );
  }

  Future<ListBoolPair> _hubChildTranscriptLines(String id, int width) async {
    final handle = subagentManager[id];
    final childSession = await openChildSession(handle?.sessionId ?? '');
    final records = await childSession?.getEntries() ?? const [];
    return (
      _renderedTranscript(
        records,
        width,
        empty: '(no records yet — the child appends as it runs)',
      ),
      _hubChildRunning(handle),
    );
  }

  List<String> _renderedTranscript(
    List<SessionRecord> records,
    int width, {
    required String empty,
  }) {
    return records.isEmpty
        ? [empty]
        : trajectoryLines(trajectorySnapshotOf(records), width: width);
  }

  /// A child counts as live until its terminal status lands.
  bool _hubChildRunning(SubagentHandle? handle) => switch (handle?.status) {
    SubagentStatus.running || SubagentStatus.queued => true,
    _ => false,
  };

  /// The live-follow ticker: re-reads the open transcript every
  /// [_hubFollowInterval] while its subject runs; a null [id] cancels it.
  void _armHubFollow(String? id, {required bool running}) {
    hubFollowTimer?.cancel();
    hubFollowTimer = null;
    if (id == null || !running) return;
    hubFollowTimer = Timer.periodic(
      _hubFollowInterval,
      (_) => _hubFollowTick(),
    );
  }

  /// One live-follow tick: re-push the open transcript, or disarm when the
  /// subject closed meanwhile.
  void _hubFollowTick() {
    final current = hubTranscriptId;
    if (current == null) {
      hubFollowTimer?.cancel();
      hubFollowTimer = null;
      return;
    }
    unawaited(_pushHubTranscript(current));
  }

  /// Lazily wires the hub's event subscriptions (once per session). The
  /// subagent-events subscription refreshes the open overlay whenever a
  /// child changes; the task-starts subscription renders the start block.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void hubEnsureEventSubs() {
    hubSubagentEventsSub ??= subagentManager.events.listen((_) {
      if (tuiController == null) return;
      final transcriptId = hubTranscriptId;
      if (transcriptId != null) {
        unawaited(_pushHubTranscript(transcriptId));
      } else {
        // Refresh-only (issue #382): a child event may refresh an open
        // hub, never force it open over the user's chat — the model
        // drops the push while the overlay is closed.
        _pushHubTree(refreshOnly: true);
      }
    });
    hubTaskStartsSub ??= taskConfig.jobManager.starts.listen(_onTaskJobStarted);
  }

  /// Cancels the hub's timer and subscriptions (REPL teardown).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void hubTeardown() {
    hubFollowTimer?.cancel();
    hubFollowTimer = null;
    unawaited(hubSubagentEventsSub?.cancel());
    hubSubagentEventsSub = null;
    unawaited(hubTaskStartsSub?.cancel());
    hubTaskStartsSub = null;
  }

  // ----------------------------------------------------------------------
  // Background-task blocks (AC4)
  // ----------------------------------------------------------------------

  /// The transcript width for block rendering: the TUI's live width, or
  /// the classic 80 columns in line mode.
  /// The card-render width seam (gh-1433 E8): the LIVE TUI width — the
  /// controller tracks every WindowSizeMsg the program processes, so a
  /// window widen applies to the next card without a restart; the log
  /// face wraps at [logFaceCardWrapWidth] instead of a fake pane width;
  /// line mode keeps its legacy 80-column fallback.
  int get _hubBlockWidth =>
      tuiController?.termWidth ?? (logIsUi ? logFaceCardWrapWidth : 80);

  /// The card text mode (gh-1433 AC9): the LOG face soft-wraps — nothing
  /// silently ellipsized; the TUI pane clips at its live width; line
  /// mode keeps its legacy clip.
  CardTextFit get _cardTextFit => logIsUi ? CardTextFit.wrap : CardTextFit.clip;

  /// The detail-line budget (gh-1433 AC9): the log face spends the card
  /// body budget so a long `log:` path survives whole; the pane keeps
  /// issue #429's compact cap.
  int get _cardDetailMaxLength =>
      logIsUi ? logFaceCardMaxBodyChars : maxShellJobDetailLength;

  /// `/task` background agent start: a distinct block opens in the
  /// transcript the moment the job registers.
  void _onTaskJobStarted(TaskJob job) {
    // Event-driven waiting-row enter (issue #450): the awaited child joins
    // the row the moment it registers (issue #520 AC3).
    unawaited(waiting.push());
    // The status board row appears on spawn (gh-1415 delta 7).
    subagentBoard.refresh();
    _renderTaskBlock(
      TaskBlock(
        kind: 'agent',
        id: job.id,
        state: TaskBlockState.running,
        label: '${job.agent} — ${job.task}',
      ),
    );
  }

  /// A `/task` job settled: the block closes with its status + elapsed.
  void onTaskJobSettledBlock(TaskJob job) {
    // The status board row flashes + collapses on settle (gh-1415 delta 9).
    subagentBoard.refresh();
    final result = job.result;
    _renderTaskBlock(
      TaskBlock(
        kind: 'agent',
        id: job.id,
        state: switch (job.status) {
          TaskJobStatus.completed => TaskBlockState.done,
          TaskJobStatus.failed => TaskBlockState.failed,
          TaskJobStatus.aborted => TaskBlockState.aborted,
          TaskJobStatus.queued ||
          TaskJobStatus.running => TaskBlockState.running,
        },
        label: '${job.agent} — ${job.task}',
        elapsed: result == null ? null : result.duration.inMilliseconds / 1000,
        detail: result?.id,
      ),
    );
  }

  /// A background shell job started (`bash` background): the board
  /// registers the live card (issue #429). Line mode prints nothing here —
  /// the terminal card carries the truth at settle; TUI mode shows the
  /// live region.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void onShellJobStarted(ShellJobEntry job) {
    jobBoard.start(
      TaskBlock(
        kind: 'bash',
        id: job.id,
        state: TaskBlockState.running,
        label: job.command,
        // Issue #2201 AC2: adopted processes carry their marker on the
        // board card — the user sees WHAT is tracked. Issue #2265: a
        // boot re-adopted native job resolved its original harness log,
        // so the card names it instead of claiming no capture.
        detail: job.isAdopted
            ? (job.logPath.isEmpty
                  ? 'adopted pid ${job.pid} — no captured log'
                  : 'adopted pid ${job.pid} — log: ${job.logPath}')
            : null,
      ),
    );
    _jobBoardAfterMutation();
    // Event-driven waiting-row enter (issue #450).
    unawaited(waiting.jobStarted(job));
  }

  /// A background shell job settled: truthful terminal state in place —
  /// done/failed/timed out/stopped/lost, never "running" forever.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void onShellJobSettledBlock(ShellJobEntry job) {
    final state = shellJobPhaseOf(
      isRunning: job.isRunning,
      exitCode: job.exitCode,
      stopReason: job.stopReason,
    );
    if (!taskBlockStateIsTerminal(state)) return;
    jobBoard.settle(
      job.id,
      state: state,
      elapsed: DateTime.now().difference(job.startedAt).inMilliseconds / 1000,
      exitCode: job.exitCode,
      detail: shellJobCardDetail(
        id: job.id,
        cwd: job.cwd,
        logPath: job.logPath,
        state: state,
        exitCode: job.exitCode,
        // AC9: the log face's budget keeps a long `log:` path whole.
        maxLength: _cardDetailMaxLength,
      ),
    );
    _jobBoardAfterMutation();
  }

  /// After every board mutation: drain terminal material into the
  /// transcript, refresh the TUI's live region, persist the records.
  void _jobBoardAfterMutation() {
    _printBoardLines(
      jobBoard.takeTranscriptLines(width: _hubBlockWidth, fit: _cardTextFit),
    );
    tuiController?.setJobBoard(jobBoard.liveLines(width: _hubBlockWidth));
    unawaited(persistJobBoard());
  }

  /// Persists the board as `shell_job_registry` custom records (issue #429
  /// AC9): a resumed session rebuilds from these and never shows "running".
  ///
  /// Issue #539: the writes are CHAINED — a wave of near-simultaneous job
  /// starts fires one persist per mutation, and un-chained appends can land
  /// out of order. A stale snapshot finishing LAST would win
  /// `latestRecords` on resume: 4 of 5 running jobs silently vanished from
  /// the registry (observed: "1 background task lost" for 5 live jobs).
  /// Chained, the last queued write carries the newest snapshot.
  ///
  /// gh-1073: a byte-identical snapshot is skipped — the ledger is
  /// latest-snapshot-wins, so re-appending unchanged payloads only grew
  /// the session file (29k snapshots = 3.65 GB on the ticket's session).
  ///
  /// gh-1590: the appends are also RATE-BOUNDED — only the first board
  /// mutation inside a persist window ([ledgerSnapshotPersistInterval])
  /// appends; the rest coalesce behind the trailing flush leg, because
  /// only the latest snapshot is ever read. `force` bypasses the window
  /// for the shutdown flush — the final state must reach the file even
  /// when the mutations never stopped (the deduper still suppresses a
  /// no-op flush).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> persistJobBoard({bool force = false}) {
    final currentSession = session;
    if (currentSession == null) return Future.value();
    persistChain = persistChain
        .then((_) async {
          // BEFORE the gate: an empty board must neither append nor
          // stamp the window — an empty snapshot persisting would gate
          // the first real snapshot for a whole interval. The
          // toRecords() cost on refused mutations is a capped-list
          // copy, not an encode.
          final records = jobBoard.toRecords();
          if (records.isEmpty) return;
          // gh-1622: the persist window may only coalesce TERMINAL churn.
          // A live-set GROWTH (a job started) must reach the file
          // immediately — a hard kill inside the window never runs the
          // trailing flush nor the shutdown flush, and the resume would
          // demote only the last persisted snapshot's jobs (observed:
          // "1 background task lost" for 5 live jobs). Settles keep
          // riding the window: an unpersisted settle overcounts `lost`
          // on a crash (conservative — still never "running"), an
          // unpersisted start loses the task silently.
          final liveIds = <String>{
            for (final r in records)
              if (r['state'] == TaskBlockState.running.name) '${r['id']}',
          };
          final grewLive =
              jobBoardPersistedLiveIds != null &&
              liveIds.any((id) => !jobBoardPersistedLiveIds!.contains(id));
          if (!force &&
              !grewLive &&
              !jobBoardPersistThrottle.shouldPersistNow()) {
            return;
          }
          // Serialize ONCE — the dedupe key must be the exact payload
          // that gets appended, not a second encoding of the same board.
          final json = jsonEncode(records);
          if (!jobBoardPersistDeduper.shouldPersist(json)) return;
          try {
            await currentSession.appendCustomEntry(
              customType: 'shell_job_registry',
              data: records,
            );
            jobBoardPersistDeduper.confirmPersisted();
            jobBoardPersistThrottle.confirmPersisted();
            jobBoardPersistedLiveIds = liveIds;
          } on Object {
            // The chain swallows below by design; roll the deduper back
            // first so the retried identical snapshot is NOT skipped.
            jobBoardPersistDeduper.revertFailedPersist();
            rethrow;
          }
        })
        // One failed append must not poison the chain (every later persist
        // would be skipped) nor escape as an unhandled zone error — the
        // next mutation retries with a fresh snapshot.
        .catchError((_) {});
    return persistChain;
  }

  /// Rebuilds the board from the resumed session's records. Jobs that were
  /// live at restart print their lost card after the transcript replay —
  /// prominent, not silent.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> rehydrateJobBoard() async {
    final currentSession = session;
    if (currentSession == null) return;
    // gh-1590: the persist window opens with the (re)hydrated session —
    // BEFORE the empty-ledger early return, so a session switch never
    // inherits the previous session's window.
    jobBoardPersistThrottle.reset();
    final latest = ShellJobBoard.latestRecords(
      await currentSession.getEntries(),
    );
    if (latest.isEmpty) return;
    jobBoard = ShellJobBoard.rehydrated(latest);
    // Fresh session file content: the next persist is a new snapshot, not
    // a repeat of whatever the previous session last wrote (gh-1073).
    jobBoardPersistDeduper.reset();
    jobBoardPersistedLiveIds = null;
    _printBoardLines(
      jobBoard.takeTranscriptLines(width: _hubBlockWidth, fit: _cardTextFit),
    );
  }

  /// gh-1590: the shutdown flush — a coalesced `shell_job_registry`
  /// snapshot lands NOW (the deduper suppresses a no-op) and the
  /// throttle's trailing Timer leg disarms: a pending Timer must never
  /// hold the isolate at process exit, and a job that settled inside the
  /// persist window must still reach the file (a resume rehydrates only
  /// through the latest snapshot).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> flushJobBoardPersist() {
    jobBoardPersistThrottle.dispose();
    return persistJobBoard(force: true);
  }

  /// Prints drained board lines dim - the one place board material reaches
  /// the transcript (settle drain and rehydration alike).
  void _printBoardLines(Iterable<String> lines) {
    for (final line in lines) {
      io.writeln(style.dim(line));
    }
  }

  /// Renders one task block's lines dim into the transcript.
  void _renderTaskBlock(TaskBlock block) {
    for (final line in taskBlockLines(
      block,
      width: _hubBlockWidth,
      fit: _cardTextFit,
    )) {
      io.writeln(style.dim(line));
    }
  }

  /// Registers a delivered mid-run message as a deferred panel and renders
  /// the bordered block into the transcript.
  /// Internal: shared across the agent_cli facade files.
  @internal
  DeferredPanel hubAddPanel({
    required DeferredPanelKind kind,
    required String from,
    required String body,
    String? source,
    String? replyAddress,
    DeferredPanelState state = DeferredPanelState.running,
  }) {
    final panel = hubPanels.add(
      kind: kind,
      from: from,
      body: body,
      state: state,
      source: source,
      replyAddress: replyAddress,
    );
    for (final line in deferredPanelLines(panel, width: _hubBlockWidth)) {
      io.writeln(style.dim(line));
    }
    return panel;
  }

  /// One panel per drained fabric message: the mail lands as a bordered
  /// block at delivery time, then rides the run as steering like before.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void hubPanelsForInbox(List<SubagentMessage> queued) {
    for (final message in queued) {
      hubAddPanel(
        kind: DeferredPanelKind.mail,
        from: message.fromId,
        body: message.text,
        replyAddress: message.fromId,
      );
    }
  }

  /// Run settled: every panel that rode this run completes (the dim state
  /// flip keeps the transcript the source of truth without a re-render).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void hubCompletePanels() {
    for (final id in hubPanels.transitionRunning(DeferredPanelState.complete)) {
      final panel = hubPanels[id];
      if (panel == null) continue;
      io.writeln(style.dim(deferredPanelTransitionLine(panel)));
    }
  }

  // ----------------------------------------------------------------------
  // /chain (issue #2226)
  // ----------------------------------------------------------------------

  /// `/chain` — the autonomous agent↔agent chain gate: bare prints the
  /// status (paused? spend? pending count); `continue` resets the budget
  /// and overrides the pause verdict; `stop` drops the pending agent-kind
  /// fabric mail with a tombstone receipt (user-kind mail stays queued —
  /// it is the user talking, never chain chatter). Pure dispatch; the
  /// effects live in [_printChainStatus], [_continueChain] and
  /// [_stopChainAndDropMail].
  Future<void> handleChainCommand(String rest) async {
    switch (rest.trim()) {
      case '':
        await _printChainStatus();
      case 'continue':
        await _continueChain();
      case 'stop':
        await _stopChainAndDropMail();
      default:
        io.writeln('usage: /chain [continue|stop]');
    }
  }

  /// The bare `/chain` status: gate state, budget spend and pending mail
  /// count; when paused, the verdict evidence and the escapes.
  Future<void> _printChainStatus() async {
    final guard = inboxWakePolicy.chainGuard;
    final pending = await subagentManager.pendingInboxCount(
      subagentManager.selfId,
    );
    final spend = guard == null
        ? null
        : '${guard.tokensSpent}'
              '${guard.budgetTokens > 0 ? '/${guard.budgetTokens}' : ''} tok';
    io.writeln(
      'chain: ${guard == null
          ? 'unguarded'
          : guard.paused
          ? 'PAUSED'
          : 'running'}'
      '${spend == null ? '' : ' · spend $spend'} · pending mail $pending',
    );
    final pause = guard?.pause;
    if (pause != null) {
      io.writeln(style.dim('evidence: ${pause.evidence}'));
      io.writeln(
        style.dim('/chain continue - resume · /chain stop - drop mail'),
      );
    }
  }

  /// `/chain continue`: resets the budget and overrides the pause verdict.
  Future<void> _continueChain() async {
    inboxWakePolicy.chainGuard?.continueChain();
    await persistChainState();
    io.writeln(
      'chain resumed — the budget re-armed and the verdict is '
      'overridden; queued mail wakes on the next tick',
    );
  }

  /// `/chain stop`: drops the pending agent-kind fabric mail with a
  /// tombstone receipt; user-kind mail stays queued (it is the user
  /// talking, never chain chatter).
  Future<void> _stopChainAndDropMail() async {
    final guard = inboxWakePolicy.chainGuard;
    final fabric = subagentManager.messaging;
    final mailbox = subagentManager.mailboxOf(subagentManager.selfId);
    final pending = await fabric?.peek(mailbox) ?? const <AgentMessage>[];
    var drained = const <AgentMessage>[];
    if (fabric != null && pending.isNotEmpty) {
      if (fabric is! SelectiveMessagingRepository) {
        io.writeln(
          'chain stop refused: this messaging fabric cannot preserve '
          'user mail atomically; pending mail was left untouched',
        );
        return;
      }
      // Queue fresh-id user copies BEFORE consuming the snapshot. A
      // crash now leaves at least one copy pending (the fabric's normal
      // at-least-once behavior) instead of a drain→send data-loss gap.
      for (final message in pending) {
        if (message.kind == AgentMessageKind.user) {
          await fabric.send(
            AgentMessage(
              id: newMessageId(),
              fromId: message.fromId,
              fromName: message.fromName,
              toId: message.toId,
              text: message.text,
              kind: message.kind,
              hops: message.hops,
              sentAt: message.sentAt,
            ),
          );
        }
      }
      // Consume ONLY the original snapshot. The replacement copies and
      // any mail that arrived after peek remain pending, in order.
      drained = await fabric.drainById(mailbox, {
        for (final message in pending) message.id,
      });
    }
    final dropped = [
      for (final message in drained)
        if (message.kind != AgentMessageKind.user) message,
    ];
    guard?.stopChain();
    await persistChainState();
    await scheduledReceipts.append('chain_stopped', {
      'reason': 'user',
      'dropped': dropped.length,
      'ids': [for (final message in dropped) message.id],
    });
    io.writeln(
      'chain stopped — ${dropped.length} pending message(s) dropped '
      '(tombstone in receipts.jsonl)'
      '${drained.length == dropped.length ? '' : '; user mail kept'}',
    );
  }

  // ----------------------------------------------------------------------
  // /mail and /reply (E2)
  // ----------------------------------------------------------------------

  /// `/mail` - the deferred-panel history; `/mail <id>` - one panel in
  /// full with its reply prefill.
  Future<void> handleMailCommand(String rest) async {
    final id = rest.trim();
    if (id.isEmpty) {
      if (hubPanels.panels.isEmpty) {
        io.writeln(
          'no deferred messages (mail/scheduled/steering panels appear '
          'here when they land mid-run)',
        );
        return;
      }
      for (final panel in hubPanels.panels) {
        final preview = panel.body.replaceAll('\n', ' ');
        io.writeln(
          '${panel.id.padRight(7)} ${deferredPanelKindLabel(panel.kind)} '
          'from ${panel.from} · ${panel.state.name} · '
          '${preview.length > 60 ? preview.substring(0, 60) : preview}',
        );
      }
      io.writeln(
        style.dim(
          '/mail <id> - full panel · /reply <id|address> <text> - answer',
        ),
      );
      return;
    }
    final panel = hubPanels[id];
    if (panel == null) {
      io.writeln('no panel "$id" (bare /mail lists ids)');
      return;
    }
    for (final line in deferredPanelLines(panel, width: _hubBlockWidth)) {
      io.writeln(line);
    }
    final prefill = replyPrefillFor(panel);
    if (prefill != null) io.writeln(style.dim(prefill));
  }

  /// `/reply <id|address> <text>` - direct-send to a panel's reply mailbox
  /// (absolute addresses go cross-instance) or to a live sibling id.
  Future<void> handleReplyCommand(String rest) async {
    final trimmed = rest.trim();
    final parts = trimmed.split(commandWhitespace);
    if (parts.length < 2 || parts.first.isEmpty) {
      io.writeln('usage: /reply <panel-id|agent-id|mailbox-address> <text>');
      return;
    }
    final target = parts.first;
    final text = trimmed.substring(target.length).trim();
    var address = target;
    if (!target.contains('/')) {
      // A panel id resolves to its reply address; a bare sibling id to its
      // mailbox; otherwise it is treated as an absolute address as-is.
      final resolved =
          hubPanels[target]?.replyAddress ??
          (subagentManager[target] != null
              ? subagentManager.mailboxOf(target)
              : target);
      address = resolved;
    }
    final fabric = subagentManager.messaging;
    if (fabric == null) {
      io.writeln('no messaging fabric - cannot deliver the reply');
      return;
    }
    await fabric.send(
      AgentMessage(
        id: newMessageId(),
        fromId: subagentManager.selfId,
        toId: address,
        text: text,
        sentAt: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    io.writeln('reply queued to $address');
  }
}
