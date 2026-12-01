part of 'agent_cli.dart';

// The run engine of [AgentCli] — one prompt turn end to end:
// redaction, [_runPrompt], the pre-flight ([_beginUserPrompt]), the
// outcome settle ([_settleAfterPrompt]: CodeMie re-auth, over-window
// continue, empty-reply nudge), run-error handling, the heartbeat /
// shell-job settle notices, and [_afterRun] finalization. The mutable
// per-run fields (_runStarting, _headlessMode, _autoFoldCount, …) stay
// class members of `agent_cli.dart` (extensions cannot declare instance
// fields). Also hosts [keyStatusView], the key/error-line renderer the
// run-error and command paths share. Split out to keep that file under
// the repo's line gate. Same library (a `part of`), so the extension
// sees the class's private members with no visibility change.

extension AgentCliRun on AgentCli {
  /// Key-status and error-line rendering over the live config values; built
  /// per render so `/provider` switches and the active-entry marker stay
  /// current.
  /// Internal: shared across the agent_cli facade files.
  @internal
  KeyStatusRenderer get keyStatusView => KeyStatusRenderer(
    rolesDriven: _rolesDriven,
    providerKind: _providerKind,
    explicitToken: _explicitToken,
    activeCustomName: _activeCustomName,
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
  void _abortRunOrCompaction() {
    _runAbortRequested = true;
    _activeCompactionAbort?.cancel('interrupted by user');
    _agent.abort();
  }

  /// Runs one prompt turn: pre-flight ([_beginUserPrompt]) → the agent
  /// stream → outcome settle ([_settleAfterPrompt], `true` = turn finished
  /// normally) → finalize ([_afterRun]); thrown errors land in
  /// [_handleRunError]. Auto-continuations recurse with [isAutoContinue]
  /// set, which skips the pre-flight phases.
  /// Masks secrets in user prompt text before it reaches the agent (and
  /// therefore the session JSONL) — issue #24 AC8. No-op without a
  /// pipeline (hosts without the redact wiring).
  String _redactUserText(String text) {
    final pipeline = config.redactionPipeline;
    if (pipeline == null) return text;
    return redactPrompt(pipeline, text);
  }

  Future<void> _runPrompt(
    String text, {
    bool isAutoContinue = false,
    List<TuiImageAttachment> images = const [],
  }) async {
    // herdr pane state (issue #1481): a turn is working.
    _herdrRunWorking();
    var preFlightCancelled = false;
    try {
      // gh-1241: the owner opens the usage segment lazily at the FIRST
      // drive — an idle boot or a `/sessions` switch that never drives
      // must leave the chain byte-untouched (issue #428 invariant), and
      // the marker must precede this segment's request records.
      // Per-session idempotent (auto-continuations and later turns skip).
      await markUsageSegmentStart();
      try {
        await _beginUserPrompt(isAutoContinue: isAutoContinue);
      } on CancelledException {
        // gh-1929: ONLY the PRE-FLIGHT window translates the compaction
        // layer's deliberate abort (#1085) into a user-cancel outcome —
        // the submission never went out. Pre-fix the rethrow escaped
        // [_runPrompt] entirely and crashed the process via `_startRun`'s
        // unlistened `whenComplete` chain. A cancel DURING the run (the
        // in-flight relief, the settle funnel) keeps its loud-abort
        // behavior — the outer catch below.
        preFlightCancelled = true;
        _renderUserCancel('submission cancelled');
        _submissionCancelRestorePending = true;
      }
      if (preFlightCancelled) return;
      if (images.isEmpty) {
        await _agent.prompt(_redactUserText(text));
      } else {
        // Clipboard chips (issue #276): the images ride the user message
        // as ImageContent blocks next to the text — same shape as
        // --attach.
        await _agent.promptMessage(
          UserMessage(
            content: [
              TextContent(text: _redactUserText(text)),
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
      final lastMessage = _agent.state.messages.lastOrNull;
      final finished = await _settleAfterPrompt(
        lastMessage,
        isAutoContinue: isAutoContinue,
      );
      if (finished) await _afterRun();
    } catch (error) {
      await _handleRunError(error);
    }
  }

  /// gh-1929: the ONE user-cancel rendering shared by the compaction
  /// cancel windows — a dim receipt line, never an `error:` line and
  /// never the process crash. The pre-flight cancel ([_runPrompt]) kills
  /// a submission that was never sent; the post-run cancel ([_afterRun])
  /// is bookkeeping over an already-settled turn; the headless pre-flight
  /// cancel exits with the aborted semantics ([AgentCli.runHeadless]).
  void _renderUserCancel(String note) {
    io.writeln(_style.dim(note));
  }

  /// [_runPrompt] pre-flight, real user prompts only: fresh over-window
  /// resume budget (see [_overWindowAutoResumed]) plus pre-flight
  /// compaction of an already-over-window transcript.
  Future<void> _beginUserPrompt({required bool isAutoContinue}) async {
    // GOAL #2394: the engine setting decides whether this turn's requests
    // carry record tags (structured only) — before the pre-flight
    // compaction so a merged hand-over sees the same policy.
    _syncRecordTags();
    // GOAL #2394 (D8/D9): a user turn advanced the hysteresis clock; a
    // post-run hand-over still in flight is AWAITED here so its records
    // land before this turn's pre-flight measures the transcript.
    if (!isAutoContinue) _handOverTrigger.onTurn();
    await _handOverTrigger.gate.wait();
    // Wall-clock catch-up (issue #259): records that came due while the
    // host slept (or while no tick ran) are delivered HERE, at turn start —
    // awaited before the prompt so this turn's first steering poll already
    // sees the fired reminder, instead of waiting for the next timer tick.
    try {
      if (await _scheduledMessages.deliverDue() > 0) {
        unawaited(_pushScheduledStatus());
      }
    } on Object {
      // Best-effort: a broken sweep must never block a turn.
    }
    if (isAutoContinue) return;
    _overWindowAutoResumed = false;
    // A fresh user text clears the over-window badge: the new run starts
    // clean, and only THIS run's folds may badge it (issue #438 E1).
    _autoFoldCount = 0;
    // A fresh user action opens a NEW dedup episode (issue #2119 AC1): the
    // user re-invoking the same request re-renders its failure honestly.
    _lastProviderErrorKey = null;
    // One empty-reply nudge per logical turn (issue #1085 M2b).
    _emptyReplyNudgesLeft = 1;
    // The stuck-call nudge budget refills per turn (issue #1185 E2).
    _waiting.resetToolNudges();
    // The user's explicit stop ends with the turn that was stopped
    // (issue #1085 round-1): a fresh prompt re-arms the funnel's abort
    // gate.
    _runAbortRequested = false;
    // gh-1440 skills freshness: a skill dropped on disk since the last
    // scan joins the index BEFORE this turn's request is composed (the
    // stat is metadata-only; a rescan rides `_reloadSkills` verbatim).
    // Real user prompts only — auto-continues never rescan mid-turn (I5).
    await _checkSkillsFreshness();
    // Pre-flight context guard: when the LIVE context already exceeds the
    // compaction threshold, compact BEFORE sending the request — a failed
    // post-run compaction (quota-limited smol role, provider outage) used to
    // leave every request carrying an over-window payload (ctx 240% gauge).
    try {
      // gh-1729 review: the pre-flight is where the armed E1 one-shot
      // pass must ACT (a compaction before the request) — see
      // [_maybeAutoCompact]'s `forceE1Pass`.
      await _maybeAutoCompact(forceE1Pass: true);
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
        _style.dim(
          '[pre-flight compaction failed: $error] — proceeding uncapped; '
          'it retries before the next turn',
        ),
      );
    }
  }

  /// Settles a finished agent stream: error-stop handling and the
  /// auto-continuations. Returns `true` when the turn completed and the
  /// caller should finalize with [_afterRun].
  Future<bool> _settleAfterPrompt(
    Message? lastMessage, {
    required bool isAutoContinue,
  }) async {
    if (lastMessage is AssistantMessage &&
        lastMessage.stopReason == StopReason.error) {
      if (await _maybeHandleCodeMieError(lastMessage.errorMessage ?? '')) {
        _settleContextStopLog(ContextStopOutcome.ended);
        return false;
      }
      // The loop's over-window guard refused to send: compact and continue.
      // gh-241 follow-up #5e (E2): the log tells the truth about the stop
      // BEFORE the attempts — `compacting` when they will run.
      final continuing = _contextStopContinuationArmed(
        lastMessage,
        isAutoContinue: isAutoContinue,
      );
      _settleContextStopLog(
        continuing ? ContextStopOutcome.compacting : ContextStopOutcome.ended,
      );
      var consumed = false;
      try {
        consumed = await _maybeOverWindowContinue(
          lastMessage,
          isAutoContinue: isAutoContinue,
        );
      } catch (_) {
        _settleContextStopLog(ContextStopOutcome.failed);
        rethrow;
      }
      if (consumed) return false;
      _settleContextStopLog(ContextStopOutcome.failed);
    }

    // An assistant turn that produced nothing actionable (no text, no tool
    // calls) reads as a hang; nudge the model once with "continue".
    if (_shouldContinueAfterEmptyReply(lastMessage)) {
      _emptyReplyNudgesLeft--;
      await _runPrompt('continue', isAutoContinue: true);
      return false;
    }
    return true;
  }

  /// Handles a CodeMie auth-session expiry if [message] matches one. Returns
  /// `true` when the expiry was handled and the turn is finished.
  Future<bool> _maybeHandleCodeMieError(String message) async {
    // Headless: the browser SSO re-auth awaits a human that is not there —
    // surface the error instead and let the exit code carry the failure.
    if (_headlessMode) return false;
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
  /// `_onAssistantMessageEnd` (the message-record error line) and
  /// `_handleRunError` (the thrown run-error line, plus the headless
  /// catch) — all route HERE, so the episode key covers their overlap.
  void _renderProviderError(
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
    if (classified.key == _lastProviderErrorKey) return;
    _lastProviderErrorKey = classified.key;
    io.writeln(
      keyStatusView.errorLine(
        rawMessage,
        baseUrl ?? _agent.state.model.baseUrl,
        provider: provider,
        model: model,
      ),
    );
  }

  /// One-line render of a run-level provider error over the LIVE model
  /// (the thrown-error call sites share it — the message-record path names
  /// the message's own provider/model instead).
  void _renderRunModelError(String raw) => _renderProviderError(
    raw,
    provider: _agent.state.model.provider,
    model: _agent.state.model.id,
  );

  /// Handles provider/runtime errors thrown outside the assistant stream.
  Future<void> _handleRunError(Object error) async {
    final message = '$error';
    if (await _maybeHandleCodeMieError(message)) return;
    _renderRunModelError(message);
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
    final orgUrl = codeMieOrgUrl(_agent.state.model.baseUrl);
    await _handleCodeMieSsoCommand(orgUrl);
    if (!_exited) {
      io.writeln(tuiSuccess('Re-authorized. Repeat your message to continue.'));
    }
  }

  /// Delivers a background-subagent heartbeat digest (issue #383) through
  /// the SAME channel as completion notices: busy → the steering queue
  /// (delivered at the next step boundary, the turn is never aborted);
  /// idle → a fresh run (the parent wakes). Text-only — the digest never
  /// spawns or cancels anything.
  void _deliverHeartbeatDigest(String digest) {
    if (_exited) return;
    if (isBusy) {
      _agent.steer(UserMessage.text(digest));
    } else {
      _startRun(digest);
    }
  }

  /// Called at most once per session when a background-job log with the old
  /// pre-unique-id name (`sh-<n>.log`) is written after this process booted
  /// (see [ShellJobRegistry.onStaleJobLog]): another fa on an OLDER build is
  /// running in this directory and can interleave output into shared files.
  /// Surfaced loudly — this exact skew silently poisoned tool output for a
  /// whole day before anyone found it.
  void _onStaleJobLog(String path) {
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
  void _onJobLogWarning(String message) {
    io.writeln(tuiWarning('warning: $message'));
    logDiagnostic('job log guard: $message');
  }

  Future<void> _afterRun() async {
    // A TTSR abort/inject/retry chain may still be in flight when the
    // aborted run settles; persist only once the whole chain completed.
    await _ttsr?.settled;
    _hubCompletePanels();
    await persistMessages();
    // gh-1590: a run finalize gives the job board a chance to land its
    // snapshot — UNFORCED, inside the persist window: the drain path
    // completes one run per settle notice, and a force here would append
    // one record per reaction run, defeating the coalescing. The final
    // state rides the trailing leg or the shutdown flush instead; when
    // the window is open the gate skips the encode entirely.
    await _persistJobBoard();
    try {
      // GOAL #2394 (D9): the post-run call runs under the `compacting`
      // gate — a prompt arriving meanwhile waits for it.
      await _handOverTrigger.gate.run(() => _maybeAutoCompact(postRun: true));
    } on CancelledException {
      // Abort during the POST-RUN compaction window (issue #1085 round-4
      // review): the turn has already settled and reported its outcome —
      // rethrowing here would re-enter error handling and print a
      // spurious `error: CancelledException` line over a finished turn.
      // The dim note is the receipt; the next prompt starts clean.
      _renderUserCancel('compaction interrupted');
    }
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
    final session = _session;
    final metadata = session == null ? null : await session.getMetadata();
    return {
      if (metadata != null) sessionIdEnvVar: metadata.id,
      if (metadata != null) sessionFileEnvVar: metadata.path,
      providerEnvVar: _providerKind,
      modelEnvVar: _agent.state.model.id,
      if (_deadline.isArmed)
        deadlineEpochMsEnvVar: '${_deadline.deadlineEpochMs}'
      else
        deadlineEpochMsEnvVar: '',
      ..._runtimeSecrets,
    };
  }
}

/// One AC3 post-tool narration segment (gh-1433): the text deltas that
/// streamed after ONE tool-call block of the current message. [toolCallId]
/// is stamped by the block's `ToolCallEndEvent` — the same id the
/// execution events carry — so the segment flushes after that call's
/// result row (positional even for parallel/multi-call messages).
final class _PostToolNarrationHold {
  /// The held narration deltas, in stream order.
  final StringBuffer text = StringBuffer();

  /// The tool call this segment follows; null until the call's
  /// `ToolCallEndEvent` stamps it (or never, on a degenerate stream).
  String? toolCallId;
}
