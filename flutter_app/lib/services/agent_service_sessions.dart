// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Part of agent_service.dart: the session persistence + lifecycle members
// of [AgentService] live here so the main file stays under the 2800-line
// guard. Same library, so private members resolve; notifications go
// through `notify()` (`notifyListeners` is @protected, callable only
// inside the class).

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'app_log.dart';
import 'chat_compaction_rows.dart';
import 'cli_session_presence.dart';

import 'package:fa/services/project_mount_env.dart';

import 'agent_service.dart';
import 'agent_service_background_runtime.dart';
import 'agent_service_transcript.dart';

typedef SessionStopwatchPair = (Session, Stopwatch);
typedef SessionContextListIntIntQuad = (
  SessionContext,
  List<Message>,
  int,
  int,
);

extension AgentServiceSessions on AgentService {
  /// Session-correlation env vars injected into bash tool executions (see
  /// [SessionVarsExecutionEnv]). Read live per exec, so a session (re)load
  /// or a provider/model switch is picked up by later commands. Never
  /// secret values — ids, paths, provider kinds, model ids.
  Map<String, String> sessionEnvVars() => {
    sessionIdEnvVar: ?sessionId,
    sessionFileEnvVar: ?sessionFile,
    providerEnvVar: providerKindValue,
    modelEnvVar: agent.state.model.id,
  };

  /// Searches the LIVE session's complete JSONL chain per call. The repo's
  /// search uses ranged/streamed reads where available and its bounded
  /// whole-file fallback on web/memory filesystems. A fresh service has no
  /// materialized file yet: report that honestly WITHOUT creating a session.
  Future<SessionSearchOutcome> searchSessionArchive(
    SessionSearchQuery query,
  ) async {
    final active = session;
    if (active == null) {
      return const SessionSearchOutcome(
        hits: [],
        recordsExamined: 0,
        recordsTotal: 0,
        truncated: false,
        unavailableReason:
            'no session file backs this host — nothing was searched',
      );
    }
    final metadata = await active.getMetadata();
    final heavy = await sessionSizeIfHeavy(env, metadata.path);
    final outcome = await repo.searchArchive(metadata, query);
    if (heavy == null) return outcome;
    return SessionSearchOutcome(
      hits: outcome.hits,
      recordsExamined: outcome.recordsExamined,
      recordsTotal: outcome.recordsTotal,
      truncated: outcome.truncated,
      nextContinuation: outcome.nextContinuation,
      map: outcome.map,
      truncationReason: outcome.truncationReason,
      unavailableReason: outcome.unavailableReason,
      sizeNote: heavyScanGuardLines(heavy, metadata.path).first,
    );
  }

  /// Initializes session persistence — WITHOUT creating an empty JSONL file.
  ///
  /// The session file (and the agent's mailbox address in the messaging
  /// fabric) are materialised lazily on the first [persist] run; a service
  /// that is initialised but never receives a user message leaves no file
  /// behind. [loadSession] still creates an OS-backed [session] for the
  /// restored session.
  Future<void> initialize() async {
    // A fresh/cleared session invalidates in-flight loaders (issue #199).
    loadGeneration++;
    // The session FILE materialises lazily on the first persist (an
    // untouched session never hits the disk), but the id is allocated
    // eagerly: hosts (FlutterSessionManager) key sessions by id from the
    // moment the service exists, and the prompt's messaging section needs
    // the real mailbox address before the first message.
    if (session == null && sessionId == null) {
      final id = createSessionId();
      sessionId = id;
      setMailboxPrefix(id);
    }
    // Compose the system prompt eagerly — messaging address defaults to the
    // host's local id (`main`) until the session materialises (so a brand
    // new, no-message service doesn't crash on prompt render).
    final config = this.config;
    if (config != null) {
      agent.state.systemPrompt = composeSystemPrompt(config);
    }
    // Best-effort cleanup of legacy empty sessions (no transcript — only the
    // JSONL header). Runs in the background so it never slows startup.
    unawaited(_cleanupLegacyEmptySessions());
    // The watcher only exists with a messaging fabric (production ctor);
    // lightweight test services never start a timer.
    if (subagentManagerValue != null) startInboxWatcher();
    // Sleep prevention (issues #325/#326): only the EXPLICIT session
    // hold acquires here — the default per-run hold acquires when a run
    // goes in flight (the isStreaming bracket), so an idle app never
    // pins the machine awake. A failure logs and the session continues.
    unawaited(powerAssertion?.onSessionOpened());
  }

  /// Removes every legacy empty `.jsonl` (only header) left on disk by the
  /// previous eager session-creation code paths. Idempotent and silently
  /// best-effort.
  Future<void> _cleanupLegacyEmptySessions() async {
    try {
      await repo.cleanupEmptySessions(exemptSessionId: currentSessionId);
    } on Object {
      // Never propagate — cleanup is best-effort, the next launch will
      // retry.
    }
  }

  @visibleForTesting
  Future<void> debugCleanupLegacyEmptySessions() =>
      _cleanupLegacyEmptySessions();

  /// Keeps registration, polling and attached-client input on the SAME
  /// canonical mailbox root as the opened JSONL. The launch fabric starts
  /// under the container cwd; on web that is not the mounted session slug.
  void _alignSessionMessagingRoot(SessionMetadata metadata) {
    final fabric = sessionFileFabric;
    if (fabric == null) return;
    final (root, slug) = sessionRootAndSlugForPath(
      defaultRoot: sessionsRoot,
      sessionPath: metadata.path,
      fallbackCwd: metadata.cwd,
    );
    fabric.swap(
      FileMessagingRepository(
        env: env,
        root: '$root/$slug/messages',
        decodeSessionCwd: decodeSessionCwd,
      ),
    );
  }

  /// Materialises the JSONL session file the first time persistence is
  /// required — no-op when the session is already open (e.g. loadSession).
  /// All callers that may produce a transcript ([persist], subagent
  /// follow-up messages) must go through here.
  Future<void> materialiseSessionIfNeeded() async {
    if (this.session != null) return;
    final session = await repo.create(
      JsonlSessionCreateOptions(
        cwd: env.sessionCwd,
        // Allocated eagerly in [initialize] — the file adopts it so the
        // id the host already keyed this session by stays stable.
        id: sessionId,
        metadata: {'agent': 'fa', 'model': agent.state.model.id},
      ),
    );
    this.session = session;
    final sessionMetadata = await session.getMetadata();
    sessionId = sessionMetadata.id;
    sessionFile = sessionMetadata.path;
    sessionCwd = workspacePolicy.cwdForSession(env, sessionMetadata.cwd);
    _alignSessionMessagingRoot(sessionMetadata);
    setMailboxPrefix(sessionMetadata.id);
    // The session id existed before this file did. The manager claims its
    // ownership lease HERE, before the first prompt can become a writer.
    await onSessionMaterialised?.call(sessionMetadata);
    // Follow external appends (a running fa CLI on the same session).
    _startSessionWatch();
    // The messaging section now carries the real mailbox address.
    final config = this.config;
    if (config != null) {
      agent.state.systemPrompt = composeSystemPrompt(config);
    }
    // Presence in the messaging fabric belongs to the writer only.
    if (runningAgentInput == null) {
      unawaited(
        subagentManagerValue?.messaging?.register(
          subagentManagerValue!.mailboxOf(subagentManagerValue!.selfId),
        ),
      );
    }
  }

  /// Waits until the agent becomes idle.
  Future<void> waitForIdle() => agent.waitForIdle();

  /// Transitions an attached viewer into THIS process's writer after the
  /// session manager has acquired the ownership lease. Clearing the forwarding
  /// channel alone is not sufficient: attachment disarms inbox watching and
  /// suppresses mailbox registration. A full session reload restores both in
  /// [_resumeLoadedSession], then [startInboxWatcher] re-arms delivery.
  Future<void> reloadAsSessionWriter(SessionMetadata metadata) async {
    if (runningAgentInput == null) return;
    runningAgentInput = null;
    runningAgentOwner = null;
    await loadSession(metadata);
    if (subagentManagerValue != null) startInboxWatcher();
    notify();
  }

  /// Clears the in-memory transcript and starts a new session.
  Future<void> reset() async {
    // Any in-flight load/page/fold for the outgoing session goes stale.
    loadGeneration++;
    await deleteSessionIfEmpty();
    // Detach the old session so [initialize] allocates a fresh id — the
    // old file (when it has content) stays on disk for the session list.
    session = null;
    sessionId = null;
    sessionFile = null;
    agent.reset();
    messages.clear();
    // A different (fresh) parent session owns its own subagent registry —
    // the previous session's children must not stay addressable here.
    subagentManagerValue?.reset();
    await dynamicMessages.forgetAll();
    error = null;
    persistedCount = 0;
    historyAboveCountValue = null;
    viewBranch = null;
    historyLoadErrorValue = null;
    loadingHistory = false;
    trajectoryFeed.reset();
    currentAssistantMessage = null;
    await initialize();
    notify();
  }

  /// Deletes the session file when nothing was ever said in it: a session
  /// the user never typed into must not litter the session list. Called on
  /// close/reset; best-effort — never throws.
  Future<void> deleteSessionIfEmpty() async {
    if (agent.state.messages.isNotEmpty) return;
    final session = this.session;
    if (session == null) return;
    try {
      await repo.delete(
        await session.getMetadata(),
        actor: 'app:empty-cleanup',
      );
      this.session = null;
      sessionId = null;
      sessionFile = null;
    } on Object {
      // Best-effort cleanup.
    }
  }

  /// Creates a new [AgentService] with the same config for a fresh session.
  /// The clone shares the session repository but owns its [Agent], transcript
  /// and persistence. [envOverride] gives mobile/macOS a per-session working
  /// directory without changing the environment of other open sessions.
  AgentService clone({ExecutionEnv? envOverride}) {
    final config = this.config;
    if (config == null) {
      throw StateError(
        'Cannot clone an AgentService built from a pre-constructed Agent',
      );
    }
    // Injected test streams stay reused. Production streams are rebuilt:
    // their prompt-cache affinity closure must point at the new session, not
    // the parent service's session id.
    return AgentService.withEnv(
      env: envOverride ?? env,
      config: config,
      sessionsRoot: sessionsRoot,
      redactor: redactor,
      webSearchConfig: webSearchConfig,
      workspacePolicy: workspacePolicy,
      streamFunction: shouldRecreateStreamFunctionOnClone
          ? streamFunctionFor(config)
          : agent.streamFunction,
      recreateStreamFunctionOnClone: shouldRecreateStreamFunctionOnClone,
      // Clones inherit the external-watch setting (tests disable it).
      watchExternalSessions: watchExternalSessions,
      includeSharedSessionRoots: includeSharedSessionRoots,
      resolveSecretName: resolveSecretName,
      // Clones share the live secrets env and the Keys store, so a
      // `request_secret` grant in one session is live and persisted for all.
      secretsEnv: secretsEnv,
      sessionKeys: sessionKeys,
      taskModelsStore: taskModelsStore,
      mediaModelsStore: mediaModelsStore,
      trajectorySettingsStore: trajectorySettingsStore,
      trajectoryEnabled: trajectoryEnabled,
      // Clones inherit the CURRENT approval mode (not a fresh disk read) and
      // share the store so their mode changes persist too.
      initialApprovalMode: approval.mode,
      approvalModeStore: approvalModeStore,
      // Same for the skills-access consent: the live choice + shared store.
      initialSkillsAccess: skillsAccessValue,
      skillsAccessStore: skillsAccessStore,
      // Same for the per-skill toggles (issue #1151): the live wishes +
      // shared store.
      initialSkillToggles: Map.of(skillToggles),
      skillTogglesStore: skillTogglesStore,
      // Same for the per-tool availability: the live config + shared store.
      initialToolsConfig: toolsAvailability.config,
      toolsAvailabilityStore: toolsAvailabilityStore,
      // gh-2639 AC5: the cloned session keeps the Office bridge — the
      // local-clone open path must preserve the outlook.* surface (the
      // pane's memoized api instance, or the test-injected fake).
      officeApi: officeApi,
    );
  }

  /// Loads a persisted session into the chat: the agent's context and the
  /// visible transcript are replaced by the session's active branch, and new
  /// messages append to that session. The session's effective model (the
  /// last `model_change` record at the leaf — every provider/model switch
  /// in the CLI and the app appends one) is restored: the DEFAULT chat
  /// model only applies to NEW sessions, not to reopening an old one.
  ///
  /// With [allowFullOpenFallback] (the default) a windowed-open failure
  /// degrades to the FULL open — the compatibility path. Over-budget
  /// callers (issue #381) pass false: there the fallback would whole-file
  /// read exactly the multi-hundred-MB session the load budget exists
  /// for, so the failure must propagate to the caller's refuse-guard.
  Future<void> loadSession(
    SessionMetadata metadata, {
    bool allowFullOpenFallback = true,
  }) async {
    // Generation guard (issue #199 AC5/E3): every stage re-checks — a
    // newer load owns the state and a stale loader abandons silently.
    final gen = ++loadGeneration;
    abort();
    await waitForIdle();
    final opened = await _openSessionSkeleton(
      metadata,
      allowFullOpenFallback: allowFullOpenFallback,
      gen: gen,
    );
    if (opened == null) return;
    final (session, openSw) = opened;
    final storageMs = openSw.elapsedMilliseconds;
    final history = await _loadBranchAndContext(
      session,
      gen: gen,
      storageMs: storageMs,
      openSw: openSw,
    );
    if (history == null) return;
    final (context, contextMessages, branchMs, contextMs) = history;
    final ledgerMs = await _resumeLoadedSession(
      metadata,
      session,
      context,
      contextMessages,
      gen,
    );
    if (ledgerMs == null) return;
    if (!await _replayDynamicMessages(session, contextMessages, gen)) return;
    // First interactive frame landed (composer + latest window): the
    // summary line names every phase owner (issue #262 AC0).
    AppLog.i(
      'open',
      '${metadata.id}: storage=${storageMs}ms branch=${branchMs}ms '
          'context=${contextMs}ms ledger=${ledgerMs}ms total='
          '${openSw.elapsedMilliseconds}ms '
          '(${viewBranch?.length ?? 0} records in view)',
    );
    _primeWindowedHistoryEdge(
      metadata,
      session,
      gen: gen,
      allowFullOpenFallback: allowFullOpenFallback,
    );
  }

  /// Sets the terminal zero only when the tail is the whole session. Small
  /// transcripts may probe the service-only edge; large ones keep record
  /// counts and older chunks strictly on an explicit history action.
  void _primeWindowedHistoryEdge(
    SessionMetadata metadata,
    Session session, {
    required int gen,
    required bool allowFullOpenFallback,
  }) {
    if (session.getStorage() case final WindowedSessionStorage windowed) {
      final count = windowed.hasOlder ? null : 0;
      if (gen == loadGeneration && historyAboveCountValue != count) {
        historyAboveCountValue = count;
        notify();
      }
      final size = metadata.sizeBytes;
      if (allowFullOpenFallback &&
          windowed.hasOlder &&
          size != null &&
          size <= 256 * 1024 &&
          gen == loadGeneration) {
        unawaited(refreshHistoryAboveAfterWindowMove(windowed, gen));
      }
    }
  }

  /// Stage 1 of [loadSession]: the post-idle generation check, the
  /// skeleton render (issue #199 AC2 — the session shell renders BEFORE
  /// the history parses, so the composer is live while the open runs),
  /// and the windowed open. Returns null when a newer load superseded
  /// this one; the master stopwatch starts here (issue #262 AC0 phase
  /// timing).
  Future<SessionStopwatchPair?> _openSessionSkeleton(
    SessionMetadata metadata, {
    required bool allowFullOpenFallback,
    required int gen,
  }) async {
    if (gen != loadGeneration) return null;
    final openSw = Stopwatch()..start();
    sessionId = metadata.id;
    sessionFile = metadata.path;
    sessionCwd = workspacePolicy.cwdForSession(env, metadata.cwd);
    historyAboveCountValue = null;
    messages.clear();
    notify();
    final session = await _openSessionWindowed(
      metadata,
      allowFullOpenFallback: allowFullOpenFallback,
    );
    if (gen != loadGeneration) return null;
    return (session, openSw);
  }

  /// Stage 2 of [loadSession]: the branch read and the provider-context
  /// build, re-anchored for resume parity (issue #1332 — loaded usage
  /// anchors are generation-time and phantom-report pre-compaction
  /// sizes; re-anchoring at chars/4 over the REAL projected context
  /// lets the first live turn stamp fresh usage). Returns null when a
  /// newer load superseded this one; phase timings ride the record
  /// ([openSw] is the load's master stopwatch, issue #262 AC0).
  Future<SessionContextListIntIntQuad?> _loadBranchAndContext(
    Session session, {
    required int gen,
    required int storageMs,
    required Stopwatch openSw,
  }) async {
    // Registry-only live tails (subagent/shell snapshots) contain no chat
    // rows. Backfill bounded older blocks to the nearest conversation record
    // instead of presenting a false empty session while a peer is active.
    await session.ensureConversationResident();
    if (gen != loadGeneration) return null;
    // The count belongs to the session being opened; the background
    // refresh at the end of the load fills it in.
    historyAboveCountValue = null;
    viewBranch = await session.getBranch();
    if (gen != loadGeneration) return null;
    final branchMs = openSw.elapsedMilliseconds - storageMs;
    final context = await session.buildContext();
    if (gen != loadGeneration) return null;
    final contextMs = openSw.elapsedMilliseconds - storageMs - branchMs;
    if (gen != loadGeneration) return null;
    final contextMessages = resetLoadedUsageAnchors(context.messages);
    agent.reset();
    agent.state.messages = contextMessages;
    agent.state.recordSeqs = context.recordSeqs;
    return (context, contextMessages, branchMs, contextMs);
  }

  /// Stage 3 of [loadSession]: seed the orphan-report latch (gh-1449
  /// AC6), take ownership (mailbox prefix, external-append watch),
  /// rebuild the ledger, restore the session's own model and system
  /// prompt. Returns the ledger phase time, or null when a newer load
  /// superseded this one.
  Future<int?> _resumeLoadedSession(
    SessionMetadata metadata,
    Session session,
    SessionContext context,
    List<Message> contextMessages,
    int gen,
  ) async {
    // gh-1449 AC6: seed the one-shot latch from orphan reports already
    // resident in the opened branch. Do NOT rescan up to 95 MiB of the live
    // file on every switch: a report older than the bounded window may cost
    // one repeated notice, the same accepted degradation as segment-only
    // seeding, without adding disk IO to the open critical path.
    // clear() first: the same Agent serves every subsequently opened
    // session, so the latch must be strictly per-session.
    final residentReports = <CustomRecord>[
      for (final record in viewBranch ?? const <SessionRecord>[])
        if (record case CustomRecord(customType: orphanReportRecordType))
          record,
    ];
    agent.reportedOrphanKeys
      ..clear()
      ..addAll(orphanReportKeysFromRecords(residentReports));
    this.session = session;
    _alignSessionMessagingRoot(metadata);
    setMailboxPrefix(metadata.id);
    // Subagent registry (issue #488 AC2): rehydrate THIS session's
    // children from its persisted `subagent_registry` record (raw scan)
    // and adopt transcript-only children — a reloaded/restarted session
    // must still address its subagents in task_send/task_resume/
    // task_status instead of answering "no subagent with id". Each parent
    // session owns its registry, so a switch resets the previous view.
    final subagentManager = subagentManagerValue;
    if (subagentManager != null) {
      subagentManager.reset();
      await subagentManager.rehydrate();
      if (gen != loadGeneration) return null;
    }
    // Follow external appends (a running fa CLI on the same session).
    _startSessionWatch();
    // The ledger re-projects the active branch (records carry richer
    // structure than the rebuilt message list).
    final ledgerSw = Stopwatch()..start();
    await rebuildTrajectory(records: viewBranch);
    if (gen != loadGeneration) return null;
    final ledgerMs = ledgerSw.elapsedMilliseconds;
    // Restore the session's own model: same wire kind → modelId
    // override, never a hard failure (see [_restoreSessionModel]).
    _restoreSessionModel(context.model);
    // The prompt's messaging section carries the live mailbox address.
    final activeConfig = config;
    if (activeConfig != null) {
      agent.state.systemPrompt = composeSystemPrompt(activeConfig);
    }
    if (runningAgentInput == null) {
      unawaited(
        subagentManagerValue?.messaging?.register(
          subagentManagerValue!.mailboxOf(subagentManagerValue!.selfId),
        ),
      );
    }
    persistedCount = contextMessages.length;
    currentAssistantMessage = null;
    error = null;
    return ledgerMs;
  }

  /// Stage 4 of [loadSession]: dynamic messages replay (issue #102) —
  /// materialise the session's widget definitions and splice their
  /// transcript markers back into position (the branch walk counts
  /// message records, so each marker lands right after the reply that
  /// emitted it), then swap the transcript. Returns false when a newer
  /// load superseded this one (the transcript swap must not land).
  Future<bool> _replayDynamicMessages(
    Session session,
    List<Message> contextMessages,
    int gen,
  ) async {
    await dynamicMessages.forgetAll();
    if (gen != loadGeneration) return false;
    final branch = await session.getBranch();
    final widgetMarkers = await dynamicMessages.adoptBranch(branch);
    if (gen != loadGeneration) return false;
    // gh-2554: the transcript builds from the presentation rows — the
    // same projection contextMessages walked, so the widget-marker
    // indexes stay aligned.
    final rows = await session.buildChatTranscriptRows();
    if (gen != loadGeneration) return false;
    // gh-2554 AC3: the reveal cache rides the rebuild — paging (a second
    // load), a persist flush or a session switch-back must not silently
    // un-reveal what the user opened (the compaction-path rebuild in
    // agent_service_transcript.dart applies the same splice).
    // Interleave persisted voice-call cards chronologically BEFORE anchoring
    // dynamic-widget markers so markerIndex matches the final list positions.
    final rebuilt = List.of(
      await appendVoiceCallRows(
        session,
        spliceRevealedHistory(
          chatRowsToFaChatMessages(rows, ordinaryRow: toChatMessage),
        ),
        branch: branch,
      ),
    );
    for (final (index, marker) in widgetMarkers) {
      final widgetId = marker.data?.toString() ?? '';
      // The persisted `dynamic_widget` record can sit behind compaction /
      // hidden ranges, so the raw message-count index drifts on a large
      // (windowed) session and the marker disappears from view. Anchor
      // the marker to its own tool-result row (`(widget <id>)` is unique)
      // instead; fall back to the clamped count when that row is outside
      // the loaded window.
      final at = widgetMarkerAnchorIndex(
        rebuilt,
        widgetId: widgetId,
        fallback: index,
      );
      rebuilt.insert(at, marker);
      dynamicMessages.byId(widgetId)?.markerIndex = at;
    }
    messages
      ..clear()
      ..addAll(rebuilt);
    notify();
    if (backgroundAgentRuntime != null) {
      unawaited(syncBackgroundRuntimeConfig(syncHistory: true));
    }
    return true;
  }

  /// Windowed open (issue #135): header + newest chunk only; older
  /// records page in through loadOlderHistory. Small sessions load
  /// completely either way. A windowed-open failure (a corrupt tail,
  /// an IO hiccup on the ranged-read path) falls back to the FULL
  /// Windowed open (issue #135): header + newest chunk only; older
  /// records page in through loadOlderHistory. Small sessions load
  /// completely either way. A windowed-open failure (a corrupt tail,
  /// an IO hiccup on the ranged-read path) falls back to the classic
  /// WHOLE-FILE open rather than failing the session — the compatibility
  /// path (round-4 review); paging surfaces stay null for full-open.
  /// The fallback is `wholeFileOnly`: the default full open streams over
  /// ranged reads (gh-1073), i.e. the very capability that just failed —
  /// an error-recovery retry must load through plain whole-file reads
  /// only, or a real ranged-read breakage fails the fallback identically.
  Future<Session> _openSessionWindowed(
    SessionMetadata metadata, {
    required bool allowFullOpenFallback,
  }) async {
    try {
      return await repo.open(metadata, windowed: true);
    } on Object {
      if (!allowFullOpenFallback) rethrow;
      return repo.open(metadata, wholeFileOnly: true);
    }
  }

  /// Restores the session's own model: same wire kind → modelId override;
  /// the provider itself stays the configured connection (its key lives
  /// in the Keychain, not in the session). An unresolvable or
  /// cross-kind mismatch keeps the current model — reopening a session
  /// must never hard-fail on this. Works with a config-less service
  /// too (pre-constructed agents): the kind check then compares against
  /// the agent's live model.
  ///
  /// The pin's [SessionModelPin.baseUrl]/[SessionModelPin.customProvider]
  /// fields are deliberately not consumed here: the app's restore stays
  /// the conservative kind-checked modelId override (the CLI honors the
  /// entry-name pin; the app keeps the configured Keychain connection).
  void _restoreSessionModel(SessionModelPin? sessionModel) {
    final config = this.config;
    if (sessionModel == null ||
        sessionModel.modelId.isEmpty ||
        !_sessionModelApplies(config, sessionModel)) {
      return;
    }
    if (config != null) {
      // gh-2796 AC2: mid-add-flow session opens refuse the model-pin
      // reconfigure — and since the refusal now THROWS (a rejected
      // outcome, never a silent success), the restore path must skip
      // quietly instead of leaking the throw into session open.
      if (reconfigureRefusedByAddFlow(false)) {
        debugPrint(
          '[Fa] session model restore skipped: a provider add flow is in '
          'progress (depth=$providerAddFlowDepth)',
        );
        return;
      }
      reconfigure(config.withModelId(sessionModel.modelId));
    } else {
      final model = agent.state.model;
      agent.state.model = Model(
        id: sessionModel.modelId,
        name: sessionModel.modelId,
        api: model.api,
        provider: model.provider,
        baseUrl: model.baseUrl,
        reasoning: model.reasoning,
        input: inputModalitiesFor(sessionModel.modelId),
        cost: model.cost,
        contextWindow: model.contextWindow,
        maxTokens: model.maxTokens,
        headers: model.headers,
        compat: model.compat,
      );
    }
    debugPrint(
      '[Fa] session model restored: ${sessionModel.provider}/'
      '${sessionModel.modelId}',
    );
  }

  /// Whether [sessionModel] is a same-kind model id worth restoring
  /// (compared against the configured provider kind, falling back to the
  /// agent's live wire kind when no config owns the service).
  bool _sessionModelApplies(AgentConfig? config, SessionModelPin sessionModel) {
    if (sessionModel.modelId == agent.state.model.id) return false;
    final activeApi = agent.state.model.api;
    return config == null
        ? sessionModel.provider == activeApi
        : (sessionModel.provider == config.providerKind ||
              sessionModel.provider == config.toModel().api);
  }

  /// Deletes a persisted session. Deleting the ACTIVE session starts a new
  /// empty one, so the chat never points at a removed file.
  Future<void> deleteSession(SessionMetadata metadata) async {
    final isActive = metadata.id == sessionId;
    if (isActive) {
      // In-flight loaders/pager work must not land on a deleted session.
      loadGeneration++;
      // Stop any in-flight run and let its persistence settle before the
      // session file disappears underneath it.
      abort();
      await waitForIdle();
    }
    await repo.delete(metadata);
    if (isActive) await reset();
  }

  void _startSessionWatch() {
    _stopSessionWatch();
    if (!watchExternalSessions) return;
    final file = sessionFile;
    if (file == null) return;
    sessionWatchBytes = -1;
    sessionWatchMtimeMs = -1;
    // Prime immediately, not on the first two-second tick. Drive's initial
    // pull can repair the file during that gap; taking the baseline AFTER
    // the repair made the stale in-memory projection permanent.
    unawaited(_checkSessionFileGrew());
    sessionWatchTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(_checkSessionFileGrew());
    });
  }

  Future<void> _checkSessionFileGrew() async {
    final file = sessionFile;
    if (file == null || disposed) return;
    final info = (await env.fileInfo(file)).valueOrNull;
    // The stat await spans an async gap: the service can be disposed
    // while it is in flight (gh-2391 CI — a tick resumed post-dispose
    // and bumped externalSessionRevision on the dead notifier). Nothing
    // after dispose may write.
    if (disposed || info == null) return;
    if (sessionWatchBytes < 0) {
      sessionWatchBytes = info.size;
      sessionWatchMtimeMs = info.mtimeMs;
      return;
    }
    final mtimeChanged =
        sessionWatchMtimeMs >= 0 &&
        info.mtimeMs != 0 &&
        info.mtimeMs != sessionWatchMtimeMs;
    if (info.size != sessionWatchBytes || mtimeChanged) {
      sessionWatchBytes = info.size;
      sessionWatchMtimeMs = info.mtimeMs;
      await _reloadExternalMessages();
      // The reload await is another async gap (gh-2391 follow-up): the
      // service can be disposed mid-reload — nothing after dispose may
      // write to the dead notifier.
      if (disposed) return;
      externalSessionRevision.value++;
    }
  }

  /// Pulls externally-appended rows into the visible transcript. Only
  /// while IDLE: mid-run the agent owns the state machine (streaming,
  /// tool calls) and a concurrent reload would corrupt it. A windowed
  /// session ingests just the appended tail (any history the user paged
  /// in stays put); a full-open session is re-opened fresh (cheap:
  /// header + tree index).
  Future<void> _reloadExternalMessages() async {
    final session = this.session;
    if (session == null || isStreaming) return;
    await _reloadExternalTail(session, loadGeneration);
  }

  /// The guarded tail reload ([_reloadExternalMessages] minus the idle
  /// gate): windowed ingest or fresh re-open; a torn read (the CLI
  /// mid-append) is ignored — the next poll retries.
  Future<void> _reloadExternalTail(Session session, int gen) async {
    try {
      if (session.getStorage() case final WindowedSessionStorage windowed) {
        await _ingestExternalWindowed(session, windowed, gen);
        return;
      }
      await _reopenExternalSession(session, gen);
    } on Object {
      // A torn read (the CLI mid-append): the next poll retries.
    }
  }

  /// The windowed external-append ingest: a truncation/rotation
  /// re-anchors view AND provider context (stale anything is never
  /// kept), and a plain append joins the view and grows the context.
  /// Decorative whole-file record counts stay on the explicit history
  /// path; a live append must not start one in the background.
  Future<void> _ingestExternalWindowed(
    Session session,
    WindowedSessionStorage windowed,
    int gen,
  ) async {
    final ingest = await windowed.ingestAppended();
    if (gen != loadGeneration) return;
    final ingested = ingest.reanchored
        ? await _reanchorExternalWindow(session, ingest.delta, gen)
        : ingest.delta.isEmpty ||
              await _appendExternalDelta(session, ingest.delta, gen);
    if (!ingested) return;
  }

  /// Truncation/rotation: the view (and the provider context) reset to
  /// the new tail. Returns false when a newer load superseded this one.
  Future<bool> _reanchorExternalWindow(
    Session session,
    List<SessionRecord> delta,
    int gen,
  ) async {
    viewBranch = delta;
    await applyViewBranch();
    if (gen != loadGeneration) return false;
    final context = await session.buildContext();
    if (gen != loadGeneration) return false;
    // Same resume parity as [loadSession] (issue #1332): records
    // reloaded off disk carry generation-time anchors that
    // phantom-report a pre-compaction request size.
    agent.state.messages = resetLoadedUsageAnchors(context.messages);
    agent.state.recordSeqs = context.recordSeqs;
    persistedCount = context.messages.length;
    return true;
  }

  /// Plain append: the delta joins the view and grows the provider
  /// context. Returns false when a newer load superseded this one.
  Future<bool> _appendExternalDelta(
    Session session,
    List<SessionRecord> delta,
    int gen,
  ) async {
    viewBranch?.addAll(delta);
    await applyViewBranch();
    if (gen != loadGeneration) return false;
    await _growProviderContext(session, delta);
    return gen == loadGeneration;
  }

  /// Full-open external reload: a fresh open (cheap: header + tree
  /// index) and a full reprojection.
  Future<void> _reopenExternalSession(Session session, int gen) async {
    final metadata = await session.getMetadata();
    if (gen != loadGeneration) return;
    final fresh = await repo.open(metadata);
    if (gen != loadGeneration) return;
    this.session = fresh;
    await reprojectLoadedWindow(fresh);
  }

  /// Grows the provider context append-only by the ingested delta
  /// (issue #135 round 2, provider-context full-fidelity: paging never
  /// touches the context; external appends only ever ADD). A compaction
  /// record inside the delta invalidates append-only growth — the
  /// context is rebuilt from the full view branch instead.
  Future<void> _growProviderContext(
    Session session,
    List<SessionRecord> delta,
  ) async {
    final hasCompaction = delta.any((r) => r is CompactionRecord);
    final branch = viewBranch;
    // Disk-reloaded records re-anchor (issue #1332): generation-time
    // usage describes the WRITER's context — pre-compaction for a
    // compaction delta — never this host's projection.
    if (hasCompaction || branch == null) {
      final full = await session.projectPathWithSeqs(branch ?? delta);
      agent.state.messages = resetLoadedUsageAnchors(full.messages);
      agent.state.recordSeqs = full.seqMap;
      persistedCount = full.messages.length;
      return;
    }
    final deltaProjection = await session.projectPathWithSeqs(delta);
    final projected = resetLoadedUsageAnchors(deltaProjection.messages);
    agent.state.recordSeqs = TranscriptSeqMap(
      headSeqs: [
        ...?agent.state.recordSeqs?.headSeqs,
        ...deltaProjection.seqMap.headSeqs,
      ],
      index: deltaProjection.seqMap.index,
    );
    // state.messages hands out an unmodifiable view — grow through the
    // setter (the old addAll on the getter threw UnsupportedError,
    // silently swallowed by the watcher's catch, and external appends
    // never reached the provider context).
    agent.state.messages = [...agent.state.messages, ...projected];
    persistedCount += projected.length;
  }

  void _stopSessionWatch() {
    sessionWatchTimer?.cancel();
    sessionWatchTimer = null;
  }

  /// Id of the session new messages persist to (`null` until [initialize]).
  String? get currentSessionId => sessionId;

  /// The runtime cwd of the OPEN session, resolved by [workspacePolicy].
  /// Null until a session materializes.
  String? get currentSessionCwd => sessionCwd;

  /// The config this service was created with, kept so a new session can be
  /// cloned from it (see [clone]). `null` when the service was built from a
  /// pre-constructed [Agent] (tests).
  AgentConfig? get configForClone => config;
}

extension AgentServiceSessionsOps on AgentService {
  void attachToRunningAgent({
    required SessionInputChannel input,
    required SessionLease owner,
  }) {
    runningAgentInput = input;
    runningAgentOwner = owner;
    // Only the writer consumes its inbox. A second client forwards input
    // and follows JSONL; it must never wake on, register, or drain mail.
    inboxWatchTimer?.cancel();
    inboxWatchTimer = null;
  }
}

/// Index where a persisted dynamic-widget marker belongs after replay:
/// immediately after its own tool-result row (`(widget <id>)` is unique),
/// else the clamped legacy message-count fallback.
int widgetMarkerAnchorIndex(
  List<FahChatMessage> rows, {
  required String widgetId,
  required int fallback,
}) {
  for (var i = 0; i < rows.length; i++) {
    final m = rows[i];
    if (m.role == 'tool' && m.content.contains('(widget $widgetId)')) {
      return i + 1;
    }
  }
  return fallback > rows.length ? rows.length : fallback;
}
