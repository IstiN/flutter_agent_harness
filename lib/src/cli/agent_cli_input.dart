library;

import 'dart:async';
import 'package:meta/meta.dart';
import 'headless_prompt.dart';
import 'paste_image.dart';
import 'agent_cli.dart';

// Input routing of [AgentCli] — the line-level dispatch pipeline
// (handleLine → _routePendingInput → dispatchInput → sendUserMessage →
// startRun) plus the path-led-chat guard and the restored-session replay.
// Split out of `agent_cli.dart` to keep it under the repo's line gate.
// A facade library importing `agent_cli.dart`, so the extension reaches
// the class's public/@internal surface with no other change.

extension AgentCliInput on AgentCli {
  /// Whether [trimmed] is chat that merely starts with a path-shaped token
  /// (`/a/b`, `~/…`, `./…`, `../…`): more text after the token means the
  /// user is talking to the agent, not invoking a command (issue #1152),
  /// and a bare token naming an existing file is an attachment paste —
  /// either takes the message route instead of the command dispatcher.
  ///
  /// The path-prefix/token shape comes from the shared
  /// [leadingPathLikeToken]; a bare single-segment `/word` is excluded —
  /// that shape is a slash command (`/model gpt` must keep dispatching),
  /// not a path.
  bool _isPathLedChat(String trimmed) {
    final token = leadingPathLikeToken(trimmed);
    if (token == null) return false;
    if (token.startsWith('/') && !token.contains('/', 1)) return false;
    if (trimmed.length > token.length) return true;
    return resolveInteractiveFileReference(trimmed) != trimmed;
  }

  /// Replays the transcript when the TUI opens on a restored session.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> replayRestoredSession() async {
    final resumedLabel = await resumedSessionLabel();
    if (resumedLabel != null) {
      replayRestoredHistory(agent.state.messages, resumedLabel);
    }
  }

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> handleLine(
    String line, {
    List<TuiImageAttachment> images = const [],
  }) async {
    final trimmed = line.trim();
    if (_routePendingInput(trimmed)) return;
    if (trimmed.isEmpty) return;
    // Real user input resets the inbox wake streak (the ping-pong guard).
    inboxWakePolicy.resetStreak();
    // A tool call waiting on an approval decision owns the next input line;
    // it must not be steered into the agent as a user message.
    final pendingApproval = pendingApprovalAnswer;
    if (pendingApproval != null && !pendingApproval.isCompleted) {
      pendingApproval.complete(trimmed);
      return;
    }
    if (isBusy) {
      // While a run streams, plain input steers the agent (pi semantics) —
      // but slash and bang commands still execute: /settings, /approval or
      // a quick !shell check must not wait out the stream (user report:
      // settings were unreachable mid-run; the line was steered as chat
      // text instead). Run-starting commands are refused by startRun's
      // busy guard below.
      if (trimmed.startsWith('/') || trimmed.startsWith('!')) {
        // EXCEPT path-led chat: a message that begins with a path-shaped
        // token is chat with an optional attachment (issue #1152 — a
        // folder or nonexistent path plus prose is a message, never a
        // command), not a command. It used to reach the command
        // dispatcher, fall through to startRun, and die on the busy guard
        // — silently dropped (user report: "messages that start with a
        // file go straight into the session or vanish"). Steer it with
        // the attachment marker instead.
        if (!trimmed.startsWith('!') && _isPathLedChat(trimmed)) {
          await steerResolved(trimmed, images: images);
          return;
        }
        await dispatchInput(line, trimmed, images);
        return;
      }
      await steerResolved(trimmed, images: images);
      return;
    }
    await settled;
    await dispatchInput(line, trimmed, images);
  }

  /// Routes input owned by a pending prompt (ask question, guided provider
  /// flow, or a prompted slash command like `/key set NAME` — including
  /// empty lines, which buffer or complete the pending answer). Returns
  /// whether the line was consumed.
  bool _routePendingInput(String trimmed) {
    final pendingAsk = pendingAskAnswer;
    if (pendingAsk != null && !pendingAsk.isCompleted) {
      pendingAsk.complete(trimmed);
      return true;
    }
    // A pending prompt answer can come from the guided provider flow OR
    // from a prompted slash command (e.g. `/key set NAME` in line mode).
    final pendingPrompt = pendingPromptAnswer;
    if (pendingPrompt != null && !pendingPrompt.isCompleted) {
      pendingPrompt.complete(trimmed);
      return true;
    }
    // While a guided provider flow is active but between prompts, buffer
    // the lines so the flow's next promptLine call drains them.
    if (providerFlowActive) {
      promptLineBuffer.add(trimmed);
      return true;
    }
    return false;
  }

  /// Settled, non-empty input: a shell command, a skill invocation, a slash
  /// command, or a prompt for the agent. [trimmed] overrides the raw
  /// [line] for command matching — pass only [line] when the text is
  /// already settled (e.g. the buffered redispatch). [images] ride only
  /// the final prompt; command paths never consume them.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> dispatchInput(
    String line, [
    String? trimmed,
    List<TuiImageAttachment> images = const [],
  ]) async {
    final settled = trimmed ?? line;
    if (settled.startsWith('!')) {
      await runShellCommand(settled.substring(1));
      return;
    }
    if (settled.startsWith('/skill:')) {
      await runSkillCommand(settled.substring('/skill:'.length));
      return;
    }
    // Chat that merely starts with a path-shaped token (issue #1152) is
    // never a command: it skips the dispatcher entirely and falls through
    // to the shared message tail below (viewer routing, run start with the
    // #2268 grant expiry, clipboard-image passthrough).
    if (settled.startsWith('/') && !_isPathLedChat(settled)) {
      await handleCommand(settled, images: images);
      return;
    }
    // AC7 (issue #1825): a pasted DAP invite opens the /network join
    // wizard instead of becoming an agent message.
    if (await tryDapInviteIntercept(settled)) return;
    await sendUserMessage(line, images);
  }

  /// The shared pre-run message tail of [dispatchInput]: viewer mode
  /// routes composer mail to the driving agent (#428 — zero local bytes),
  /// then the run starts with any clipboard images riding along.
  /// Leftover per-turn skill grants expire inside [startRun] at the run-start
  /// boundary — this path needs no separate bookkeeping (issue #2268).
  /// The path-guard's multi-word fallback arm reuses it so every message
  /// path gets the same bookkeeping (issue #1152 round-1).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> sendUserMessage(
    String text,
    List<TuiImageAttachment> images,
  ) async {
    if (viewer != null) {
      await viewerSend(text);
      return;
    }
    startRun(text, images: images);
  }

  /// Starts one streaming run. Every entry point funnels here — user
  /// messages, `/skill:` bodies, and the machine-started runs (job-notice,
  /// task-completion, fork-result, inbox-wake, heartbeat, replay) — so the
  /// run-start boundary is where leftover per-turn skill grants expire
  /// (issue #2268): a skill's `allowed-tools`/`disallowed-tools` policy
  /// must never silently govern a run the user never initiated. Only the
  /// `/skill:` invocation itself passes [carryTurnGrants] — the grants it
  /// armed a few lines earlier ARE the new run's policy (they then expire
  /// at the NEXT run boundary, so a reaction run the skill itself triggers
  /// starts clean).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void startRun(
    String text, {
    List<TuiImageAttachment> images = const [],
    bool carryTurnGrants = false,
  }) {
    // One streaming run at a time: a run-starting command typed mid-stream
    // (/skill:, a command alias) lands here while isBusy — refuse it with
    // a visible note instead of interleaving a second run into the same
    // session.
    if (isBusy) {
      io.writeln(
        style.dim(
          'a run is already streaming — wait for it to settle (or Ctrl+C '
          'to stop it), then retry',
        ),
      );
      return;
    }
    // gh-2764 (AC2, the machine-started-run gate): a viewer starts NO
    // provider turn — background completions, inbox wakes, scheduled
    // fires and job notices all funnel here, and none of them may drive
    // an attached session.
    if (viewer != null) {
      io.writeln(
        style.dim(
          'viewer: skipped a machine-started run — the driving agent '
          'owns this session; your composer text rides its mailbox',
        ),
      );
      return;
    }
    // The run committed: expire whatever the previous run left behind
    // unless this run IS the skill invocation that just armed fresh grants
    // (issue #2268). A busy-refused start clears nothing — the active run's
    // grants stay intact.
    if (!carryTurnGrants) {
      approval.clearTurnGrants();
    }
    // Mark the run in flight SYNCHRONOUSLY: pre-flight compaction awaits
    // before the first streamed byte, and isBusy readers (inbox watcher,
    // shell-job settle, steer-vs-start) must not start a parallel run here.
    runStarting = true;
    // Issue #429: a new agent turn opens a fresh board bucket — jobs from
    // this turn collapse/count together and older buckets age out.
    jobBoard.newTurn();
    // Issue #514: a fresh run starts unstalled — the previous run's stall
    // episode must never leak into the new bracket.
    setRunStalled(false);
    // Per-run sleep prevention (#326): the default hold acquires with the
    // run going in flight — fire-and-forget, never a reason to delay the
    // turn.
    runPowerAssertionsStarted();
    // Busy bracket HERE, not in the TUI submit handler: every run trigger
    // (submit, inbox wake, shell-job settle, scheduled message) must spin,
    // and an unbracketed trigger leaves the spinner on after the run
    // settles (the "Working… forever with an idle agent" wedge). The
    // counter is reference-counted, so the submit handler's own bracket
    // nests safely.
    tuiController?.sendBusy(true, source: 'run');
    // Path-gated skills (`paths:` frontmatter) join the prompt once the
    // agent has touched a matching file; recomposing here is idempotent.
    applyPromptComposition();
    // A pasted file path becomes an explicit [attached file: …] reference —
    // the model is told there is a file and decides itself whether and how
    // much to read (content is never inlined: paste size is unknown).
    final resolved = resolveInteractiveFileReference(text);
    if (resolved != text) {
      io.writeln(style.dim('[file] pasted path attached for the agent'));
    }
    final runSettled = runPrompt(resolved, images: images);
    settled = runSettled;
    unawaited(
      runSettled.whenComplete(() {
        tuiController?.sendBusy(false, source: 'run');
        runStarting = false;
        // herdr pane state (issue #1481): back at the composer — the same
        // settle edge the busy row drops on.
        herdrRunIdle();
        // Per-run sleep prevention (#326): the run has fully settled —
        // drop the assertion so an idle agent lets the machine sleep.
        unawaited(runPowerAssertionsSettled());
        setRunStalled(false);
        // The fold badge clears at settle whatever the outcome (issue
        // #438 AC3 «until the turn settles»; #653 — error settles too).
        autoFoldCount = 0;
        unawaited(settleLeftoverSteering());
        // Waiting-row refresh (issue #450): the busy→idle edge is where
        // the waiting row takes over from the busy row (E3/E4).
        unawaited(waiting.push());
        // Composer-queue drain on the SAME every-trigger settle edge: the
        // queue is drained by `_handleTuiQueue` only under
        // `handleTuiSubmit` — a run started by the INBOX WAKE (hub mail),
        // a shell-job settle, or a scheduled message has no pending submit
        // future, so a line typed while it streamed sat in
        // `⏵ queued (1)` forever (dap_chatter_loop CONTRACT-2, CI red on
        // 3f16ab28: the run settled at #548 and the typed СТОП never
        // submitted). Drain here once per settle chain; the guard keeps a
        // drain's own turns from re-entering.
        _drainComposerQueueAfterRun();
        if (!exited) writeIdlePrompt();
      }),
    );
  }

  /// One settle-edge queue-drain chain at a time. The drain consumes
  /// `controller.drainQueue()` — a concurrent second drain (a pending
  /// `handleTuiSubmit` drain racing this one) can only ever see an
  /// already-emptied queue and no-op, so the guard is about not STARTING
  /// duplicate chains, not about mutual exclusion of the drain call.
  void _drainComposerQueueAfterRun() {
    final controller = tuiController;
    if (controller == null || exited || drainingComposerQueue) return;
    drainingComposerQueue = true;
    unawaited(
      drainTuiQueue(controller).whenComplete(() {
        drainingComposerQueue = false;
      }),
    );
  }
}
