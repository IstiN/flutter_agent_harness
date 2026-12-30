// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// The child-compaction concern of [TaskExecutor], split out of
/// task_executor.dart for the gh-2472 god-file ceiling: the turn-boundary
/// and post-run compaction passes, the post-hide notice, the bounded
/// failure latch, the pinned-valve/hide-record helpers, and the silent
/// compaction hooks (issue #439, gh-2423 C3, gh-2492 C2). Mechanical move
/// — the bodies and call sites are unchanged; the methods ride an
/// extension so unqualified calls inside [TaskExecutor] resolve as
/// before, and the per-child state fields stay in the class.
part of 'task_executor.dart';

extension _ChildCompaction on TaskExecutor {
  /// Issue #439: proactive child compaction at the turn boundary. Returns
  /// the update that swaps the loop onto the compacted projection, or null
  /// when nothing compacted (the loop keeps its own context).
  Future<AgentLoopTurnUpdate?> _compactChildAtBoundary(
    String id,
    Agent child,
    ModelStream wiring,
    NextTurnContext nextTurn,
  ) async {
    // gh-2423 C3: a notice rides the child's next request — there is one
    // only when this boundary's assistant message still carried tool
    // calls, or a queued message (the parent's steering, the inbox)
    // opens a new turn; a final text turn with nothing queued ends the
    // run.
    final continues =
        nextTurn.message.content.whereType<ToolCall>().isNotEmpty ||
        child.hasSteering ||
        (await subagentManager?.hasPendingMessages(id) ?? false);
    if (!continues) {
      // The run ends at this boundary: the pass waits until the final
      // reply is captured ([_postRunChildCompaction]) — a hide-only pass
      // over an overhead-dominated context cuts the newest record too,
      // i.e. the reply, and the run would end with "subagent produced no
      // assistant message".
      _childPostRunCompaction.add(id);
      return null;
    }
    _childPostRunCompaction.remove(id);
    final compacted = await _compactChildIfNeeded(
      id,
      child,
      wiring: wiring,
      continues: true,
    );
    if (!compacted) return null;
    return AgentLoopTurnUpdate(
      context: Context(
        systemPrompt: nextTurn.context.systemPrompt,
        // The copy matters: the loop appends to its context list.
        messages: List.of(child.state.messages),
        tools: nextTurn.context.tools,
      ),
    );
  }

  /// The shared compaction core (issue #439): stamps the child's context
  /// pressure on its handle, and when the pressure crosses the threshold,
  /// flushes the transcript and runs ONE [AutoCompactor] pipeline — the
  /// same engine the main loop uses. Best-effort by contract: a failed
  /// pass changes nothing and the over-window guard stays the last resort.
  ///
  /// gh-1742: the pressure is RECONCILED with the provider-reported usage
  /// (`max(estimate, observed input+cacheRead)` — invariant 1), the
  /// window resolves from the shared registry (invariant 2), and an
  /// observed-over-headroom crossing runs the pass FORCED (invariant 4 /
  /// AC5) so the compactor's own estimate-basis re-check cannot skip it.
  Future<bool> _compactChildIfNeeded(
    String id,
    Agent child, {
    required ModelStream wiring,
    int incomingTokens = 0,
    bool probe = false,
    bool continues = true,
  }) async {
    final manager = subagentManager;
    if (manager == null || childSessionFactory == null) return false;
    final window = _childContextWindow(wiring.model);
    if (window <= 0) return false;
    // gh-2098: the host's `compaction:` tuning applies over the
    // forWindow curve for children too — the same policy the main
    // agent's gate rides; null keeps the curve byte-identically.
    final settings = applyCompactionTuning(
      CompactionSettings.forWindow(window),
      window: window,
      tuning: compactionTuning,
    );
    final transcriptEst = estimateRequestTokens(
      child.state.messages,
      systemPrompt: child.state.systemPrompt,
      tools: child.state.tools,
    );
    // Provider truth: the last completed request's accepted context
    // (E1: null without a usable report — estimate-only, legacy shape).
    final observed = lastObservedContextTokens(child.state.messages);
    final est = transcriptEst + incomingTokens;
    final decision = assessContextPressure(
      estimatedTokens: est,
      observedTokens: observed,
      contextWindow: window,
      settings: settings,
    );
    // Pressure stamp: the reconciled transcript-basis pressure (estimate
    // plus the trailing incoming prompt), what task_status shows.
    _stampChildPressure(
      id,
      model: wiring.model,
      estTokens: transcriptEst + incomingTokens,
      observedTokens: observed,
      window: window,
    );
    if (!decision.triggered) {
      // gh-2423 C3: under the trigger, the honest near-limit notice —
      // once per cycle, a steering message consumed before the child's
      // next request (the same text the main agent gets).
      _maybeNoteChildNearLimit(
        id,
        child,
        tokens: est,
        window: window,
        settings: settings,
        continues: continues,
      );
      return false;
    }
    // Issue #1924 bounded-failure latch: after [_maxChildCompactionFailures]
    // consecutive failed passes, boundary passes stop — every further pass
    // is a heavy LLM call the broken surface will burn at every boundary
    // (the #1914-shape silent no-op loop). The parent-visible stamp is on
    // the handle; pressure stamps keep flowing so the parent watches the
    // wall approach and can resume (probe: true — the recovery funnel
    // attempts ONE pass) or respawn the child (a fresh run resets).
    if (!probe &&
        (_childCompactionFailures[id] ?? 0) >=
            TaskExecutor._maxChildCompactionFailures) {
      return false;
    }
    final runForced = _updateForcedLatch(
      id,
      observed,
      needsForce: decision.needsForce,
      observedTriggered: decision.observedTriggered,
    );
    await _flushChildTranscript(id, child);
    final session = _childSessions[id];
    if (session == null) return false;
    final before = est - incomingTokens;
    final pass = await _runChildCompactionPass(
      id: id,
      session: session,
      child: child,
      window: window,
      settings: settings,
      wiring: wiring,
      runForced: runForced,
    );
    if (!pass.ok) {
      _noteChildCompactionFailure(id, 'pass failed: ${pass.error}');
      return false; // The guard remains the last resort.
    }
    final after = estimateRequestTokens(
      child.state.messages,
      systemPrompt: child.state.systemPrompt,
      tools: child.state.tools,
    );
    if (after < before) {
      // Post-compaction invariant (#387): the flush cursor restarts at the
      // projected length so later flushes append only new messages.
      _childSessionWrites[id] = child.state.messages.length;
      _childCompactionFailures.remove(id);
      manager.noteCompactionHealth(id);
      manager.recordCompaction(id, freedTokens: before - after);
      // gh-2423 C3: the hide gets its honest notice (N from the pass
      // receipt, Y/X from the same estimate the trigger used).
      await _noteChildPostHide(
        id,
        child,
        hiddenRecords: pass.hiddenRecords,
        tokensBefore: before,
        tokensNow: after,
        window: window,
        continues: continues,
      );
      return true;
    }
    if (pass.attempted) {
      // An ATTEMPTED pass that freed nothing is the #1914 shape (repeated
      // cut point): count it as failed. A gate-DECLINED no-op
      // (`attempted == false` — the engine's own shouldCompact re-check
      // sees the transcript under the trigger, e.g. the resume probe
      // where only + incomingTokens crossed it) is healthy: no stamp, no
      // count, the guard remains the last resort.
      _noteChildCompactionFailure(
        id,
        'pass freed nothing (repeated cut point?)',
      );
    }
    return false;
  }

  /// gh-2423: the pass deferred from the run's last boundary — the same
  /// pass the boundary would have run, AFTER the final reply was read
  /// into the child's result, so no hide can take the deliverable with
  /// it. No-op when the run ended without a deferred pass.
  Future<void> _postRunChildCompaction(
    String id,
    Agent child, {
    required ModelStream wiring,
  }) async {
    if (!_childPostRunCompaction.remove(id)) return;
    await _compactChildIfNeeded(id, child, wiring: wiring, continues: false);
  }

  /// gh-2423 C3: the child's post-hide notice — exactly one per hide pass
  /// that hid records ([hiddenRecords]); re-arms the near-limit latch (the
  /// context dropped, the next crossing is a new cycle). [continues]: the
  /// child's run goes on past this boundary (the notice rides its next
  /// request); otherwise it is deferred to the next run.
  Future<void> _noteChildPostHide(
    String id,
    Agent child, {
    required int hiddenRecords,
    required int tokensBefore,
    required int tokensNow,
    required int window,
    required bool continues,
  }) async {
    if (hiddenRecords <= 0) return;
    final snapshot = await child.workingSetStore?.load();
    final line = postHideNoticeLine(
      hiddenRecords: hiddenRecords,
      tokensNow: tokensNow,
      tokensBefore: tokensBefore,
      window: window,
      hasWorkingSet: snapshot != null && !snapshot.isClear,
      estimated: TaskExecutor._childNoticeNumbersEstimated,
    );
    if (line.isEmpty) return;
    final record = contextNoticeEnvelope(line);
    if (continues) {
      child.queueContextNotice(UserMessage.text(record));
    } else {
      _childDeferredNotices.putIfAbsent(id, () => <String>[]).add(record);
    }
    _childNearLimitLatches.putIfAbsent(id, ContextNoticeLatch.new).rearm();
  }

  /// Counts one failed pass and stamps the actionable parent-visible error
  /// on the handle (issue #1924): from the FIRST failure the parent sees
  /// the running count; at the budget the stamp names the latch.
  void _noteChildCompactionFailure(String id, String cause) {
    final failures = (_childCompactionFailures[id] ?? 0) + 1;
    _childCompactionFailures[id] = failures;
    subagentManager?.noteCompactionHealth(
      id,
      error:
          'child compaction failed $failures consecutive passes '
          '($cause)${failures >= TaskExecutor._maxChildCompactionFailures ? ' — latched: no further boundary passes this run' : ''}; '
          'the context keeps growing toward the window; parent: '
          'task_resume this child (the resume probes one compaction '
          'pass) or respawn the task',
    );
  }

  /// Runs ONE [AutoCompactor] pipeline for the child — the same engine the
  /// main loop uses. Best-effort by contract: a failed pass reports
  /// `(ok: false, error: …)` and nothing changes; `attempted` reports
  /// whether the engine actually attempted a pass (issue #1924 review
  /// round 1) — a gate-declined no-op is a healthy non-attempt.
  Future<OkAttemptedErrorHiddenRecords> _runChildCompactionPass({
    required String id,
    required Session session,
    required Agent child,
    required int window,
    required CompactionSettings settings,
    required ModelStream wiring,
    required bool runForced,
  }) async {
    final hooks = _SilentCompactionHooks();
    // gh-2423 C3: N of the post-hide notice is counted from the SESSION
    // (BOTH hide mechanisms — `hidden_range` and the structured
    // `compact_checkpoint`), the same basis as the main agent's notice;
    // the pass-reported figure is only the fallback of an unreadable
    // session.
    final knownHides = await _hideRecordIdsOf(session);
    try {
      final smol = rolesResolver?.resolveRole(smolModelRole);
      await AutoCompactorFactory(
        session: session,
        state: child.state,
        window: window,
        settings: settings,
        // gh-2492 C2: the child's pinned records ride the mechanical
        // trim valve too — a pinned record never leaves the LIVE context.
        pinnedMessages: await _childPinnedValveMessages(id, session),
        sources: AutoCompactorSources(
          smolStream: smol?.stream,
          // Invariant 2 (gh-1742 review round 1, comment 6): compaction
          // LLM calls ride the smol model WITH the registered window —
          // the roles-config Model carries the stale catalog value (the
          // copilot-1M-vs-256k shape), so the checkpoint payload budget
          // and summarizer window must come from the registry truth.
          smolModel: smol == null
              ? null
              : withRegisteredContextWindow(smol.model, contextWindowRegistry),
          mainStream: wiring.stream,
          mainModel: wiring.model,
        ),
        hooks: hooks,
        engine: compactionEngine ?? CompactionEngine.structured,
        force: runForced,
      ).run();
    } on Object catch (error) {
      return (
        ok: false,
        attempted: hooks.attempted,
        error: '$error',
        hiddenRecords: await _newlyHiddenRecords(
          session,
          knownHides,
          fallback: hooks.hiddenRecords,
        ),
      );
    }
    return (
      ok: true,
      attempted: hooks.attempted,
      error: null,
      hiddenRecords: await _newlyHiddenRecords(
        session,
        knownHides,
        fallback: hooks.hiddenRecords,
      ),
    );
  }

  /// gh-2492 C2: the child's pinned messages for the mechanical trim
  /// valve — every MessageRecord the session's pin replay currently pins
  /// (the task prompt, the newest steering). Empty when the session
  /// cannot be read (best-effort by contract) or nothing is pinned.
  Future<List<Message>> _childPinnedValveMessages(
    String id,
    Session session,
  ) async {
    if (_childSteeringPins[id] == null) return const [];
    try {
      final branch = await session.getBranch();
      final pinned = pinnedRecordIdsOf(branch);
      if (pinned.isEmpty) return const [];
      return [
        for (final record in branch)
          if (record is MessageRecord && pinned.contains(record.id))
            record.message,
      ];
    } on Object {
      return const [];
    }
  }

  /// The hide-record ids of [session] (null when the session cannot be
  /// read — the caller then falls back to the pass-reported figure).
  Future<Set<String>?> _hideRecordIdsOf(Session session) async {
    try {
      return hiddenRangeIdsIn(await session.getEntries());
    } on Object {
      return null;
    }
  }

  /// The records a compaction run hid: the hide records of [session]
  /// appended after [knownHides]; [fallback] when the snapshot or the
  /// re-read was impossible.
  Future<int> _newlyHiddenRecords(
    Session session,
    Set<String>? knownHides, {
    required int fallback,
  }) async {
    if (knownHides == null) return fallback;
    try {
      return newlyHiddenRecordCount(await session.getEntries(), knownHides);
    } on Object {
      return fallback;
    }
  }
}

/// Silent compaction hooks: a child has no TUI — the handle's compaction
/// receipt ([SubagentManager.recordCompaction]) is the observability
/// surface (issue #439).
final class _SilentCompactionHooks extends AutoCompactorHooks {
  _SilentCompactionHooks();

  /// Whether the engine ATTEMPTED any pass (issue #1924 review round 1):
  /// a gate-declined no-op (`shouldCompact` re-check declines — e.g. the
  /// resume probe where only `+ incomingTokens` crossed the trigger while
  /// the transcript sits under it) fires NO pass and NO attempt — the
  /// caller must never read that healthy no-op as a failed pass.
  bool attempted = false;

  /// Session records hidden behind the child's compaction boundary over
  /// the run (gh-2423 C3: N of the child's post-hide notice).
  int hiddenRecords = 0;

  @override
  void onPass(AutoCompactorPass pass) {
    attempted = true;
    hiddenRecords += pass.hiddenRecords;
  }

  @override
  void onRetry(int attempt, int maxAttempts, Duration backoff, Object error) {}

  @override
  void onDone(int passes, int tokens, {String? reason}) {
    if (passes > 0) attempted = true;
  }

  @override
  void onBothRolesFailed(Object lastError) {}
}
