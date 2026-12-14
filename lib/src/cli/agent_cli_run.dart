// The run engine of [AgentCli] — one prompt turn end to end:
// redaction, [runPrompt], the pre-flight ([beginUserPrompt]), the
// outcome settle ([settleAfterPrompt]: CodeMie re-auth, over-window
// continue, empty-reply nudge), run-error handling, the heartbeat /
// shell-job settle notices, and [afterRun] finalization. The mutable
// per-run fields (_runStarting, headlessMode, autoFoldCount, …) stay
// class members of `agent_cli.dart` (extensions cannot declare instance
// fields). Also hosts [keyStatusView], the key/error-line renderer the
// run-error and command paths share. Split out to keep that file under
// the repo's line gate. A facade library importing `agent_cli.dart`, so the
// extension reaches the class's public/@internal surface with no other change.
library;
import 'dart:async';
import 'dart:convert';
import 'package:meta/meta.dart';
import 'key_status.dart';
import 'provider_error_text.dart';
import '../cancel_token.dart';
import '../context.dart';
import '../env/session_vars_execution_env.dart';
import '../session_deadline.dart';
import '../providers/codemie_sso.dart';
import '../providers/provider_common.dart'
    show
        
        authExpiredProvider,
        
        
        
        
        
        
        
        
        stripAuthExpiredMarker;
import '../tools/shell_jobs.dart';
import '../redact/redaction_hooks.dart';
import '../types.dart';
// The interactive dart_tui REPL is VM-only (raw terminal + FFI); web builds
// of the root library get a no-op stub with the same host-facing API.
import 'paste_image.dart';
import 'tui_theme.dart';
import 'agent_cli.dart';
extension AgentCliRun on AgentCli {
  /// Key-status and error-line rendering over the live config values; built
  /// per render so `/provider` switches and the active-entry marker stay
  /// current.
  /// Internal: shared across the agent_cli facade files.
  @internal
  KeyStatusRenderer get keyStatusView => KeyStatusRenderer(
    rolesDriven: rolesDriven,
    providerKind: providerKind,
    explicitToken: explicitToken,
    activeCustomName: activeCustomName,
    red: tuiError,
    secureKeys: config.secureKeys,
    customProviders: config.customProviders,
    envVarIsSet: config.envVarIsSet,
    envVarValue: config.envVarValue,
  );
  /// Ctrl+C (issue #1085 M3): stop the streaming run AND any in-flight
  /// compaction. During pre-flight / post-run compaction `_activeRun` is
  /// null (and during relief the run token alone would not reach the
  /// summarizer), so the user-wired compaction token carries the abort.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void abortRunOrCompaction() {
    runAbortRequested = true;
    activeCompactionAbort?.cancel('interrupted by user');
    agent.abort();
  }
  /// Runs one prompt turn: pre-flight ([beginUserPrompt]) → the agent
  /// stream → outcome settle ([settleAfterPrompt], `true` = turn finished
  /// normally) → finalize ([afterRun]); thrown errors land in
  /// [handleRunError]. Auto-continuations recurse with [isAutoContinue]
  /// set, which skips the pre-flight phases.
  /// Masks secrets in user prompt text before it reaches the agent (and
  /// therefore the session JSONL) — issue #24 AC8. No-op without a
  /// pipeline (hosts without the redact wiring).
  /// Internal: shared across the agent_cli facade files.
  @internal
  String redactUserText(String text) {
    final pipeline = config.redactionPipeline;
    if (pipeline == null) return text;
    return redactPrompt(pipeline, text);
  }
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> runPrompt(
    String text, {
    bool isAutoContinue = false,
    List<TuiImageAttachment> images = const [],
  }) async {
    // herdr pane state (issue #1481): a turn is working.
    herdrRunWorking();
    var preFlightCancelled = false;
    try {
      // gh-1241: the owner opens the usage segment lazily at the FIRST
      // drive — an idle boot or a `/sessions` switch that never drives
      // must leave the chain byte-untouched (issue #428 invariant), and
      // the marker must precede this segment's request records.
      // Per-session idempotent (auto-continuations and later turns skip).
      await markUsageSegmentStart();
      try {
        await beginUserPrompt(isAutoContinue: isAutoContinue);
      } on CancelledException {
        // gh-1929: ONLY the PRE-FLIGHT window translates the compaction
        // layer's deliberate abort (#1085) into a user-cancel outcome —
        // the submission never went out. Pre-fix the rethrow escaped
        // [runPrompt] entirely and crashed the process via `startRun`'s
        // unlistened `whenComplete` chain. A cancel DURING the run (the
        // in-flight relief, the settle funnel) keeps its loud-abort
        // behavior — the outer catch below.
        preFlightCancelled = true;
        renderUserCancel('submission cancelled');
        submissionCancelRestorePending = true;
      }
      if (preFlightCancelled) return;
      if (images.isEmpty) {
        await agent.prompt(redactUserText(text));
      } else {
        // Clipboard chips (issue #276): the images ride the user message
        // as ImageContent blocks next to the text — same shape as
        // --attach.
        await agent.promptMessage(
          UserMessage(
            content: [
              TextContent(text: redactUserText(text)),
              for (final image in images)
                ImageContent(
                  data: base64Encode(image.bytes),
                  mimeType: image.mimeType,
                ),
            ],
            timestamp: DateTime.now(),
          ),
        );
      }
      final lastMessage = agent.state.messages.lastOrNull;
      armRepetitionFailureFrom(lastMessage);
      final finished = await settleAfterPrompt(
        lastMessage,
        isAutoContinue: isAutoContinue,
      );
      if (finished) await afterRun();
    } catch (error) {
      await handleRunError(error);
    }
  }
  /// gh-1929: the ONE user-cancel rendering shared by the compaction
  /// cancel windows — a dim receipt line, never an `error:` line and
  /// never the process crash. The pre-flight cancel ([runPrompt]) kills
  /// a submission that was never sent; the post-run cancel ([afterRun])
  /// is bookkeeping over an already-settled turn; the headless pre-flight
  /// cancel exits with the aborted semantics ([AgentCli.runHeadless]).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void renderUserCancel(String note) {
    io.writeln(style.dim(note));
  }
  /// [runPrompt] pre-flight, real user prompts only: fresh over-window
  /// resume budget (see [overWindowAutoResumed]) plus pre-flight
  /// compaction of an already-over-window transcript.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> beginUserPrompt({required bool isAutoContinue}) async {
    // GOAL #2394: the engine setting decides whether this turn's requests
    // carry record tags (structured only) — before the pre-flight
    // compaction so a merged hand-over sees the same policy.
    syncRecordTags();
    // GOAL #2394 (D8/D9): a user turn advanced the hysteresis clock; a
    // post-run hand-over still in flight is AWAITED here so its records
    // land before this turn's pre-flight measures the transcript.
    if (!isAutoContinue) handOverTrigger.onTurn();
    await handOverTrigger.gate.wait();
    // Wall-clock catch-up (issue #259): records that came due while the
    // host slept (or while no tick ran) are delivered HERE, at turn start —
    // awaited before the prompt so this turn's first steering poll already
    // sees the fired reminder, instead of waiting for the next timer tick.
    try {
      if (await scheduledMessages.deliverDue() > 0) {
        unawaited(pushScheduledStatus());
      }
    } on Object {
      // Best-effort: a broken sweep must never block a turn.
    }
    if (isAutoContinue) return;
    overWindowAutoResumed = false;
    // gh-2763: every real user turn starts with a clean repetition
    // verdict and a fresh turn clock (the recovery diagnostic's elapsed).
    repetitionLoopFailureTurn = false;
    repetitionFailureAt = DateTime.now();
    // A fresh user text clears the over-window badge: the new run starts
    // clean, and only THIS run's folds may badge it (issue #438 E1).
    autoFoldCount = 0;
    // A fresh user action opens a NEW dedup episode (issue #2119 AC1): the
    // user re-invoking the same request re-renders its failure honestly.
    lastProviderErrorKey = null;
    // One empty-reply nudge per logical turn (issue #1085 M2b).
    emptyReplyNudgesLeft = 1;
    // The stuck-call nudge budget refills per turn (issue #1185 E2).
    waiting.resetToolNudges();
    // The user's explicit stop ends with the turn that was stopped
    // (issue #1085 round-1): a fresh prompt re-arms the funnel's abort
    // gate.
    runAbortRequested = false;
    // gh-1440 skills freshness: a skill dropped on disk since the last
    // scan joins the index BEFORE this turn's request is composed (the
    // stat is metadata-only; a rescan rides `reloadSkills` verbatim).
    // Real user prompts only — auto-continues never rescan mid-turn (I5).
    await checkSkillsFreshness();
    // Pre-flight context guard: when the LIVE context already exceeds the
    // compaction threshold, compact BEFORE sending the request — a failed
    // post-run compaction (quota-limited smol role, provider outage) used to
    // leave every request carrying an over-window payload (ctx 240% gauge).
    try {
      // gh-1729 review: the pre-flight is where the armed E1 one-shot
      // pass must ACT (a compaction before the request) — see
      // [maybeAutoCompact]'s `forceE1Pass`.
      await maybeAutoCompact(forceE1Pass: true);
    } on CancelledException {
      rethrow;
    } on Object catch (error) {
      // BEST-EFFORT by contract (the lazy boot cap's backstop transplanted
      // to the turn): an unexpected throw — broken stdout mid-report, a
      // provider quirk escaping the degradation ladder — must not kill
      // the turn. The request is still legal (over-trigger is
      // under-window by definition here; over-window resumes were capped
      // by the local-trim boot valve) and the next turn retries.
      io.writeln(
        style.dim(
          '[pre-flight compaction failed: $error] — proceeding uncapped; '
          'it retries before the next turn',
        ),
      );
    }
  }
  /// Settles a finished agent stream: error-stop handling and the
  /// auto-continuations. Returns `true` when the turn completed and the
  /// caller should finalize with [afterRun].
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<bool> settleAfterPrompt(
    Message? lastMessage, {
    required bool isAutoContinue,
  }) async {
    if (lastMessage is AssistantMessage &&
        lastMessage.stopReason == StopReason.error) {
      if (await _maybeHandleCodeMieError(lastMessage.errorMessage ?? '')) {
        settleContextStopLog(ContextStopOutcome.ended);
        return false;
      }
      // The loop's over-window guard refused to send: compact and continue.
      // gh-241 follow-up #5e (E2): the log tells the truth about the stop
      // BEFORE the attempts — `compacting` when they will run.
      final continuing = contextStopContinuationArmed(
        lastMessage,
        isAutoContinue: isAutoContinue,
      );
      settleContextStopLog(
        continuing ? ContextStopOutcome.compacting : ContextStopOutcome.ended,
      );
      var consumed = false;
      try {
        consumed = await maybeOverWindowContinue(
          lastMessage,
          isAutoContinue: isAutoContinue,
        );
      } catch (_) {
        settleContextStopLog(ContextStopOutcome.failed);
        rethrow;
      }
      if (consumed) return false;
      settleContextStopLog(ContextStopOutcome.failed);
    }
    // An assistant turn that produced nothing actionable (no text, no tool
    // calls) reads as a hang; nudge the model once with "continue".
    if (shouldContinueAfterEmptyReply(lastMessage)) {
      emptyReplyNudgesLeft--;
      await runPrompt('continue', isAutoContinue: true);
      return false;
    }
    return true;
  }
  /// Handles a CodeMie auth-session expiry if [message] matches one. Returns
  /// `true` when the expiry was handled and the turn is finished.
  Future<bool> _maybeHandleCodeMieError(String message) async {
    // Headless: the browser SSO re-auth awaits a human that is not there —
    // surface the error instead and let the exit code carry the failure.
    if (headlessMode) return false;
    if (authExpiredProvider(message) != 'codemie') return false;
    await _handleCodeMieAuthExpired(message);
    return true;
  }
  /// Renders ONE provider-failure console line (issue #2119): the raw
  /// payload lands in fa.log (AC4 — the console may classify, the log
  /// never loses content), the line itself is classified
  /// ([KeyStatusRenderer.errorLine] — category → human text → one matching
  /// recovery), and the dedup gate (AC1) keeps ONE line per failure
  /// episode: a stall-then-retry sequence re-dying with the same failure
  /// prints no second raw dump, while DISTINCT concurrent failures (a
  /// different key) always render.
  ///
  /// The two renderers that could print one failure twice —
  /// `onAssistantMessageEnd` (the message-record error line) and
  /// `handleRunError` (the thrown run-error line, plus the headless
  /// catch) — all route HERE, so the episode key covers their overlap.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void renderProviderError(
    String rawMessage, {
    String? provider,
    String? model,
    String? baseUrl,
  }) {
    final classified = classifyProviderFailure(
      rawMessage,
      provider: provider,
      model: model,
    );
    logDiagnostic('provider error raw sid=$logSid: $rawMessage');
    if (classified.key == lastProviderErrorKey) return;
    lastProviderErrorKey = classified.key;
    io.writeln(
      keyStatusView.errorLine(
        rawMessage,
        baseUrl ?? agent.state.model.baseUrl,
        provider: provider,
        model: model,
      ),
    );
  }
  /// One-line render of a run-level provider error over the LIVE model
  /// (the thrown-error call sites share it — the message-record path names
  /// the message's own provider/model instead).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void renderRunModelError(String raw) => renderProviderError(
    raw,
    provider: agent.state.model.provider,
    model: agent.state.model.id,
  );
  /// Handles provider/runtime errors thrown outside the assistant stream.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> handleRunError(Object error) async {
    final message = '$error';
    if (await _maybeHandleCodeMieError(message)) return;
    renderRunModelError(message);
  }
  /// Shared handler for a detected CodeMie auth-session expiry: strips the
  /// machine marker, prints a short error, launches the browser SSO flow, and
  /// tells the user to repeat the message.
  Future<void> _handleCodeMieAuthExpired(String rawMessage) async {
    final stripped = stripAuthExpiredMarker(compactProviderError(rawMessage));
    io.writeln(tuiError('error: $stripped'));
    io.writeln(
      tuiWarning(
        'CodeMie session expired — opening browser to re-authorize...',
      ),
    );
    final orgUrl = codeMieOrgUrl(agent.state.model.baseUrl);
    await handleCodeMieSsoCommand(orgUrl);
    if (!exited) {
      io.writeln(tuiSuccess('Re-authorized. Repeat your message to continue.'));
    }
  }
  /// Delivers a background-subagent heartbeat digest (issue #383) through
  /// the SAME channel as completion notices: busy → the steering queue
  /// (delivered at the next step boundary, the turn is never aborted);
  /// idle → a fresh run (the parent wakes). Text-only — the digest never
  /// spawns or cancels anything.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void deliverHeartbeatDigest(String digest) {
    if (exited) return;
    if (isBusy) {
      agent.steer(UserMessage.text(digest));
    } else {
      startRun(digest);
    }
  }
  /// Called at most once per session when a background-job log with the old
  /// pre-unique-id name (`sh-<n>.log`) is written after this process booted
  /// (see [ShellJobRegistry.onStaleJobLog]): another fa on an OLDER build is
  /// running in this directory and can interleave output into shared files.
  /// Surfaced loudly — this exact skew silently poisoned tool output for a
  /// whole day before anyone found it.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void onStaleJobLog(String path) {
    final name = path.split('/').last;
    io.writeln(
      tuiWarning(
        'warning: $name was just written by an older fa build also running '
        'in this directory — its output can interleave with stale job logs. '
        'Restart that fa instance on this binary to fix.',
      ),
    );
    logDiagnostic('stale old-format job log detected: $path');
  }
  /// Low-disk guard fired at most once per background job (issue #919):
  /// its log writes stopped (free space under the safety threshold), the
  /// job itself keeps running with degraded capture.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void onJobLogWarning(String message) {
    io.writeln(tuiWarning('warning: $message'));
    logDiagnostic('job log guard: $message');
  }
  /// gh-2763: a settled catalogued repetition verdict arms the
  /// failed-turn recovery framing for [afterRun] — the verdict is the
  /// structured one only, never prose matching. Shared by the REPL
  /// settle ([runPrompt]) and the headless drive ([runHeadless]); the
  /// headless clock uses a plain `=` so a reused instance's second run
  /// measures its own turn, not the first run's.
  @internal
  void armRepetitionFailureFrom(Message? lastMessage) {
    if (lastMessage is! AssistantMessage) return;
    if (!isNonReplayableFinishFailure(lastMessage)) return;
    repetitionLoopFailureTurn = true;
    repetitionFailureAt = DateTime.now();
  }

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> afterRun() async {
    // A TTSR abort/inject/retry chain may still be in flight when the
    // aborted run settles; persist only once the whole chain completed.
    await ttsr?.settled;
    hubCompletePanels();
    await persistMessages();
    // gh-1590: a run finalize gives the job board a chance to land its
    // snapshot — UNFORCED, inside the persist window: the drain path
    // completes one run per settle notice, and a force here would append
    // one record per reaction run, defeating the coalescing. The final
    // state rides the trailing leg or the shutdown flush instead; when
    // the window is open the gate skips the encode entirely.
    await persistJobBoard();
    // gh-2763 failed-turn recovery: a repetition turn below the
    // compaction trigger ends failed immediately (no announce, no pass);
    // at/over the trigger the ONE existing post-run pass runs under the
    // explicit failed-turn framing. The turn stays failed either way —
    // compaction is recovery bookkeeping, never a resurrection.
    final recoveringRepetition = repetitionLoopFailureTurn;
    var recoveryAnnounced = false;
    try {
      // GOAL #2394 (D9): the post-run call runs under the `compacting`
      // gate — a prompt arriving meanwhile waits for it.
      final compacted = await handOverTrigger.gate.run(
        () => maybeAutoCompact(
          postRun: true,
          // The announce fires INSIDE the trigger decision — only when a
          // pass will actually run (AC6's exact output order; below the
          // trigger nothing is printed and nothing runs, AC7).
          onTriggered: recoveringRepetition
              ? () {
                  recoveryAnnounced = true;
                  io.writeln(
                    style.dim(
                      'recovering context after a failed repetition turn',
                    ),
                  );
                }
              : null,
        ),
      );
      if (recoveringRepetition) {
        _settleRepetitionRecovery(
          announced: recoveryAnnounced,
          reliefSucceeded: compacted,
        );
      }
    } on CancelledException {
      // Abort during the POST-RUN compaction window (issue #1085 round-4
      // review): the turn has already settled and reported its outcome —
      // rethrowing here would re-enter error handling and print a
      // spurious `error: CancelledException` line over a finished turn.
      // The dim note is the receipt; the next prompt starts clean.
      renderUserCancel('compaction interrupted');
      if (recoveringRepetition) {
        _settleRepetitionRecovery(
          announced: recoveryAnnounced,
          reliefSucceeded: false,
          cancelled: true,
        );
      }
    }
  }

  /// gh-2763: the honest tail of a repetition turn's recovery bookkeeping
  /// — the completion/skip/failure line plus the bounded diagnostic
  /// record (provider/model/raw reason/attempt count/elapsed/outcome;
  /// no answer text). The repetition error stays the primary verdict.
  void _settleRepetitionRecovery({
    required bool announced,
    required bool reliefSucceeded,
    bool cancelled = false,
  }) {
    final outcome = cancelled
        ? 'cancelled'
        : !announced
        ? 'below-trigger'
        : reliefSucceeded
        ? 'pass'
        : 'pass-failed';
    final elapsed = repetitionFailureAt == null
        ? null
        : DateTime.now().difference(repetitionFailureAt!);
    logDiagnostic(
      'repetition turn recovery sid=$logSid '
      'provider=${agent.state.model.provider} '
      'model=${agent.state.model.id} raw=repeat attempts=1 '
      '${elapsed == null ? '' : 'elapsed_ms=${elapsed.inMilliseconds} '}'
      'recovery=$outcome',
    );
    if (!announced) return; // below the trigger: failed turn, no framing.
    io.writeln(
      style.dim(
        cancelled
            ? 'context recovery failed; original turn failed'
            : reliefSucceeded
            ? 'context recovery complete; original turn failed'
            : 'context recovery incomplete; original turn failed',
      ),
    );
  }
  /// gh-1556: the armed deadline rides along as `FA_DEADLINE_EPOCH_MS`, so
  /// a mid-session `/timer` adjustment is picked up by the next command —
  /// the chip, the request line and the shell all see the ONE clock.
  /// Unarmed, the key still rides as an EMPTY scrub sentinel: `LocalShell`
  /// merges the overlay OVER `Platform.environment`, so omitting the key
  /// would leave a stale host-exported `FA_DEADLINE_EPOCH_MS` visible to
  /// bash children after `/timer clear` — and `resolveSessionDeadline`
  /// treats an empty value as feature-off, exactly like no export.
  /// (Relocated from agent_cli.dart for the 2800-line loc gate.)
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<Map<String, String>> sessionEnvVars() async {
    final session = this.session;
    final metadata = session == null ? null : await session.getMetadata();
    return {
      if (metadata != null) sessionIdEnvVar: metadata.id,
      if (metadata != null) sessionFileEnvVar: metadata.path,
      providerEnvVar: providerKind,
      modelEnvVar: agent.state.model.id,
      if (deadline.isArmed)
        deadlineEpochMsEnvVar: '${deadline.deadlineEpochMs}'
      else
        deadlineEpochMsEnvVar: '',
      ...runtimeSecrets,
    };
  }
}
/// One AC3 post-tool narration segment (gh-1433): the text deltas that
/// streamed after ONE tool-call block of the current message. [toolCallId]
/// is stamped by the block's `ToolCallEndEvent` — the same id the
/// execution events carry — so the segment flushes after that call's
/// result row (positional even for parallel/multi-call messages).
/// Internal: shared across the agent_cli facade files.
@internal
final class PostToolNarrationHold {
  /// The held narration deltas, in stream order.
  final StringBuffer text = StringBuffer();
  /// The tool call this segment follows; null until the call's
  /// `ToolCallEndEvent` stamps it (or never, on a degenerate stream).
  String? toolCallId;
}
