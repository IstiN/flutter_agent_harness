// gh-2507: the end-of-run headless compaction — compact on exit. Formerly
// a `part of` so it saw the library-private AgentCli surface (same layout
// as `agent_cli_headless_exit.dart`) — a facade library importing
// `agent_cli.dart`, so the extension reaches the class's public/@internal
// surface with no other change.
library;

import 'package:meta/meta.dart';

import '../cancel_token.dart';
import '../compaction/context_notices.dart';
import '../compaction/newest_user_turn.dart';
import '../compaction/token_estimation.dart';

import 'agent_cli.dart';
import 'agent_cli_model_caps.dart';
import 'headless_config.dart';

/// The exit-compaction pass of a headless run (gh-2507): [AgentCli.runHeadless]
/// calls [compactOnHeadlessExit] after the background-job drain and before
/// the session seal, so a cached factory session (dev → rework → review
/// legs over the SAME session file) resumes with minimal cold-start
/// tokens instead of riding the full raw history of every previous leg.
///
/// gh-2895 (AC4): the pass keeps the request snapshot wired
/// (`mergedHandOver: true`) — when no separate smol role exists the mode
/// table selects the WARM-CACHE merged hand-over (1 LLM call over the S0
/// prefix, ~100% cacheRead) instead of the standalone digest that
/// re-uploads the same history uncached on the very same model; a
/// distinct smol role still rides standalone on smol (mode table row 3).
extension AgentCliExitCompaction on AgentCli {
  /// One bounded compaction pass over the run's raw history, fired BELOW
  /// the mid-run window trigger on purpose: the FLOOR gates it
  /// (`compactOnExitFloorReached` — the net-win line a trivial one-turn
  /// session stays under), not the trigger. The fold rides the warm-cache
  /// merged hand-over when no distinct smol role exists (gh-2895 AC4);
  /// a distinct smol role keeps the cheap standalone digest. The honest
  /// record is doubled: the pass appends its own
  /// checkpoint, and the post-hide notice is PERSISTED at the session
  /// leaf naming the run-exit boundary — the next leg's first request
  /// carries it (an in-memory queue would die with the process).
  ///
  /// Best-effort by contract: every failure is reported dim and the run
  /// exits exactly as it would have — a dead summarizer must never flip
  /// a finished run's verdict, and the next resume simply re-reads the
  /// raw history (today's behavior).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> compactOnHeadlessExit() async {
    final messages = agent.state.messages;
    // The floor measures FOLDABLE history: the newest real user turn — at
    // exit that is the original assignment — never folds (the gh-241
    // rule every bounding tier shares), so its tokens are not history the
    // pass could remove. Everything AROUND it (its tool calls, results,
    // answers) is foldable. A lone huge prompt clears no floor by this
    // measure: there is nothing behind it to fold.
    final assignment = newestRealUserTurnIndex(messages);
    final foldable = [
      for (var i = 0; i < messages.length; i++)
        if (i != assignment) messages[i],
    ];
    // The gate, in order (gh-2507 + gh-2892): the kill switch
    // (`headless.compactOnExit: false` — the A/B knob, resolved at boot
    // through `--[no-]compact-on-exit` > `FA_COMPACT_ON_EXIT` > config),
    // the session-reuse intent (an unnamed one-shot `fa -p` run skips —
    // nobody can ever resume the throwaway default session by name —
    // unless the switch was explicitly forced on), the engine's own
    // enablement, a requested abort, the window-aware floor (below
    // `max(4096, window × ratio)` the fold costs more than the next
    // leg's cached raw-resume; a learned message-cap proximity folds
    // anyway). Pure and unit-tested in headless_config_test; the reason
    // rides the diagnostic log (the line the A/B measurement reads).
    final headless = config.headless;
    final skip = compactOnExitSkipReason(
      hasSession: this.session != null,
      compactOnExit: headless.compactOnExit,
      compactionEnabled: effectiveCompactionSettings.enabled,
      abortRequested: runAbortRequested,
      messageCount: foldable.length,
      estimatedTokens: estimateContextTokens(foldable).tokens,
      explicitSessionTarget: config.sessionName != null || config.resume,
      compactOnExitAlways: headless.compactOnExitAlways,
      contextWindowTokens: cliEffectiveContextWindow,
      minWindowRatio: headless.compactOnExitMinWindowRatio,
      learnedMessageCap: modelCaps.learnedCapFor(agent.state.model),
    );
    if (skip != null) {
      logDiagnostic('exit-compaction skipped sid=$logSid: $skip');
      return;
    }
    // Unreachable in practice (skip == null implies hasSession), kept
    // for the non-null promotion the pass body reads `session` through.
    final session = this.session;
    if (session == null) return;
    // gh-2892 AC4: the pass is explicitly best-effort, so it runs under
    // the DEDICATED exit budget — min(mid-run judge budget, the
    // `compactOnExitTimeoutSeconds` knob) — never the mid-run 300s that
    // exists because failing mid-run bricks a maxed-out session. The
    // budget rides the compactor's per-attempt timeout + child
    // CancelToken cancellation (gh-740 M1): a stalled summarizer is
    // cancelled at the deadline, no partial checkpoint lands, and the
    // finished run exits exactly as it would have.
    final exitBudget = Duration(seconds: headless.compactOnExitTimeoutSeconds);
    final judgeBudget = Duration(
      seconds: config.compactionJudgeBudgetSeconds ?? 300,
    );
    final attemptBudget = exitBudget < judgeBudget ? exitBudget : judgeBudget;
    final tokensBefore = liveRequestTokens();
    // Best-effort covers the WHOLE pass's session I/O (gh-2507 review):
    // the snapshot read below and the persisted notice at the bottom sit
    // inside the same guard as the compaction call — any exit-pass
    // failure (a disk-full write included) stays ONE dim line on a
    // finished run and never flips its verdict (gh-1589 semantics).
    try {
      // gh-2423 C3: the hide snapshot the post-hide notice counts
      // against.
      final knownHiddenRanges = hiddenRangeIdsIn(await session.getEntries());
      pushBusyPhase('Compacting context…');
      final ({bool reportedPass, int donePasses}) outcome;
      try {
        // One bounded pass, forced past the trigger's own under-target
        // re-check (the floor is the gate — the trigger was never the
        // point). The label keeps the pass distinguishable in the
        // compaction diagnostics from a mid-run auto fold.
        //
        // gh-2895 (AC4): the snapshot stays wired — `selectCompactionMode`
        // picks the warm-cache merged hand-over when no distinct smol
        // role exists, standalone on smol when it does. The pre-gh-2895
        // `mergedHandOver: false` threw the S0 prefix away and made the
        // same main model re-upload the whole history uncached.
        outcome = await runAutoCompact(
          '[compacted-on-exit]',
          force: true,
          attemptBudgetOverride: attemptBudget,
        );
      } finally {
        pushBusyPhase('');
      }
      if (!outcome.reportedPass) {
        // 0 passes = the engine folded nothing (the session was already
        // compacted this run, or its gate declined) — a quiet no-op, not
        // a failure. ≥ 1 pass without a report = a local-trim-only ladder
        // or a failed one: no checkpoint landed, and the in-memory trim
        // (if any) dies with the process — honest dim line, raw session.
        final quiet = outcome.donePasses == 0;
        logDiagnostic(
          'exit-compaction ${quiet ? 'no-op' : 'failed'} sid=$logSid '
          'passes=${outcome.donePasses}',
        );
        if (!quiet) {
          io.writeln(
            style.dim(
              'exit compaction failed — no checkpoint landed; the session '
              'stays raw and the next resume re-reads the full history',
            ),
          );
        }
        return;
      }
      final after = liveRequestTokens();
      logDiagnostic(
        'exit-compaction done sid=$logSid tokens≈$after (estimate; '
        'was ≈$tokensBefore)',
      );
      // The honest record: PERSISTED at the leaf (no next request exists
      // in this run to queue it on), so the resumed session opens with
      // the boundary named. The notice's own clauses carry what the
      // resume flow depends on: the count, the context now/before on the
      // harness's basis, and that the working set is pinned. The append
      // rides the same guard — a failed notice write is an exit-pass
      // failure like any other.
      await emitPostHideNotice(
        knownHiddenRanges: knownHiddenRanges,
        tokensBefore: tokensBefore,
        tokensNow: after,
        persistAtLeaf: true,
        atRunExit: true,
      );
    } on CancelledException {
      // The user stopped the exit window; the turn already settled and
      // reported its outcome — the session stays raw, honestly.
      logDiagnostic('exit-compaction cancelled sid=$logSid');
    } on Object catch (error) {
      logDiagnostic('exit-compaction failed sid=$logSid: $error');
      io.writeln(
        style.dim(
          'exit compaction failed: $error — the session stays raw; '
          'the next resume re-reads the full history',
        ),
      );
    }
  }
}
