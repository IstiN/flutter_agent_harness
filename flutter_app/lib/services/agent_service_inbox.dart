// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Part of agent_service.dart: the background inbox machinery of
// [AgentService] — mailbox re-addressing, the fabric inbox watcher, the
// wake-on-mail re-entry and the background-shell settle notice — lives
// here so the main file stays under the 2800-line guard. Same library,
// so private members resolve; notifications go through `notify()`.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'app_log.dart';

import 'package:fa/apps/js_app_error_channel.dart';
import 'package:fa/sandbox/persistent_web_env.dart';
import 'package:fa_ui/fa_ui.dart'
    show FaChatMessage, FaVoiceCallCard, FaVoiceCallTurn;
import 'agent_service.dart';

/// One turn in a persisted/live voice-call card.
typedef VoiceCallTranscriptTurn = ({String role, String text});

/// Summary row for the Voice Chat panel's recent-calls strip.
typedef RecentVoiceCallSession = ({
  String title,
  Duration duration,
  String? sessionId,
  DateTime? at,
});

extension AgentServiceInbox on AgentService {
  /// Re-addresses the instance's mailboxes and re-arms scheduled-message
  /// delivery: records that came due under a previous session's mailbox
  /// surface in the now-active one (start() is an idempotent re-arm +
  /// drain) instead of stranding in a mailbox nobody drains.
  void setMailboxPrefix(String id) {
    subagentManagerValue?.mailboxPrefix = id;
    // Issue #426: child session headers carry `metadata.parent` from the
    // manager's parentSessionId — pinned empty at construction because
    // the session id does not exist yet. Assign it here (the moment the
    // id materializes) so children of THIS session link back to it
    // instead of being written with `parent: ""`.
    subagentManagerValue?.parentSessionId = id;
    // Lightweight test services (pre-constructed agent) have no fabric.
    // Attached clients must not re-address or schedule owner mail delivery.
    if (subagentManagerValue == null || runningAgentInput != null) return;
    unawaited(scheduledMessages.start());
  }

  @visibleForTesting
  bool get inboxWatcherActiveForTest => inboxWatchTimer != null;

  /// Internal: shared across the agent_service facade files.
  void startInboxWatcher() {
    // Statics need the class qualifier from an extension (bare names
    // don't resolve to the extended type's statics).
    if (!AgentService.enableInboxWatcher || runningAgentInput != null) return;
    final manager = subagentManagerValue;
    if (manager != null) {
      final fabric = manager.messaging;
      final root = fabric is FileMessagingRepository
          ? fabric.rootForDiagnostics
          : 'unknown';
      debugPrint(
        '[fah][inbox] watcher armed for ${manager.mailboxOf(manager.selfId)} '
        'root=$root',
      );
    }
    inboxWatchTimer ??= Timer.periodic(const Duration(seconds: 3), (_) {
      // Every other tick (≈6s): refresh the messaging-fabric heartbeat so
      // agent_directory reports this instance as live between mails.
      if (fabricHeartbeatTick++ % 2 == 0) _touchFabricHeartbeat();
      // Catch-up sweep: a record whose owning service died before its
      // timer fired (app restart, sheet dispose) is delivered here into
      // the live mailboxes so the reminder still surfaces (issue #59).
      unawaited(scheduledMessages.deliverDue());
      unawaited(_wakeOnInboxMail());
    });
  }

  /// Best-effort fabric heartbeat; a broken fabric never breaks the watch
  /// loop.
  void _touchFabricHeartbeat() {
    final manager = subagentManagerValue;
    final fabric = manager?.messaging;
    if (fabric == null) return;
    unawaited(fabric.touch(manager!.mailboxOf(manager.selfId)));
  }

  /// Called when a background shell job settles: the completion re-enters
  /// the conversation as a system notice (sendText steers mid-run and
  /// starts a fresh turn while idle — the same flow as inbox mail). A
  /// foreground consumer that took the result inline skips the notice —
  /// the registry settle bookkeeping itself always runs (issue #562).
  /// Internal: shared across the agent_service facade files.
  void onShellJobSettled(ShellJobEntry job) {
    if (disposed || !job.notifyOnSettle) return;
    _settleShellJob(job, shellJobOwnerSettleHandler);
  }

  void _settleShellJob(
    ShellJobEntry job,
    Future<bool> Function(ShellJobEntry job)? handler,
  ) {
    if (handler == null || job.ownerSubagentId == null) {
      _sendShellJobSettleNoticeToMain(job);
      return;
    }
    unawaited(_routeOwnedShellJobSettle(job, handler));
  }

  bool _shouldNotifyOwnerSettle(ShellJobEntry job) =>
      !disposed && job.notifyOnSettle;

  Future<bool> _runOwnerSettleHandler(
    ShellJobEntry job,
    Future<bool> Function(ShellJobEntry job) handler,
  ) async {
    try {
      return await handler(job);
    } on Object catch (error) {
      debugPrint('[fah][shell-job] owner settle handler failed: $error');
      return false;
    }
  }

  Future<void> _routeOwnedShellJobSettle(
    ShellJobEntry job,
    Future<bool> Function(ShellJobEntry job) handler,
  ) async {
    final handled = await _runOwnerSettleHandler(job, handler);
    if (!handled && _shouldNotifyOwnerSettle(job)) {
      _sendShellJobSettleNoticeToMain(job);
    }
  }

  void _sendShellJobSettleNoticeToMain(ShellJobEntry job) {
    unawaited(
      sendText(
        '<system-notice>\n'
        'Background shell job ${job.id} finished with exit code '
        '${job.exitCode}.\n'
        'Command: ${job.command}\n'
        'Log: ${job.logPath}\n'
        'Check the result with bash_job (action: output) or by reading the '
        'log file, and act on it when the result was awaited.\n'
        '</system-notice>',
      ),
    );
  }

  /// Called when a background `task` job settles (issue #958, the same
  /// async-result flow the CLI wires): the settled child's result re-enters
  /// the conversation — sendText steers mid-run and starts a fresh turn
  /// while idle, so an idle orchestrator wakes on its subagents' completion
  /// instead of sitting silent until the user pings.
  /// Internal: shared across the agent_service facade files.
  void onTaskJobCompleted(TaskJob job) {
    if (disposed) return;
    unawaited(sendText(taskAsyncResultNotice(job)));
  }

  /// Called when the JS-app error channel (gh-1164 Part B) delivers a
  /// gated render/runtime/load notice for an app of this session: the
  /// notice re-enters the conversation as a system notice — sendText
  /// steers mid-run (the authoring agent sees the failure inside its
  /// live turn and reacts) and starts a fresh turn while idle (AC5: a
  /// user-visible system note; app-bound sessions pick it up from the
  /// session tree / inbox, never a silent drop).
  ///
  /// gh-1164 review (thread 3): delivery is ROUTED, not broadcast — the
  /// notice reaches only the session bound to the app
  /// (`apps/<appId>/session.json`, maintained by the app-open path).
  /// Every live AgentService subscribes the channel, but a service that
  /// is not the bound session drops the notice silently: one JS app
  /// error must never spawn a system-notice turn in unrelated sessions.
  /// With no (readable, well-formed) binding the notice falls back to
  /// delivery here — never a silent drop.
  /// Internal: shared across the agent_service facade files.
  void onJsAppError(JsAppErrorNotice notice) {
    if (disposed) return;
    unawaited(_deliverJsAppErrorNotice(notice));
  }

  Future<void> _deliverJsAppErrorNotice(JsAppErrorNotice notice) async {
    final boundId = await _appBoundSessionId(notice.appId);
    if (boundId != null && boundId != currentSessionId) {
      return; // another session owns the app — its service delivers
    }
    if (disposed) return;
    await sendText(
      '<system-notice>\n'
      '${notice.notice}\n'
      'The app source changed since a previous identical report may have '
      'been silenced — fix the error in the app source and re-render; the '
      'user does not need to act as the error clipboard.\n'
      '</system-notice>',
    );
  }

  /// Reads the app→session binding (`apps/<appId>/session.json`;
  /// [js_app_navigation.dart] writes it when a session binds to an app).
  /// Returns null when the binding is absent, unreadable, or malformed —
  /// the routing fallback then keeps the notice (delivery, not drop).
  Future<String?> _appBoundSessionId(String appId) async {
    try {
      final raw = await env.readTextFile('apps/$appId/session.json');
      final text = raw.valueOrNull;
      if (text == null) return null;
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) {
        final id = decoded['sessionId']?.toString();
        if (id != null && id.isNotEmpty) return id;
      }
    } on Object {
      // Unusable binding = no binding: fall back to delivery here.
    }
    return null;
  }

  Future<void> _wakeOnInboxMail() async {
    final manager = subagentManagerValue;
    if (manager == null || inboxWakeRunning || disposed) return;
    if (isStreaming || agent.state.isStreaming) return;
    // The lane decision (gh-1180): user-kind mail always wakes; delivered
    // scheduled self-mail is EXEMPT from the cap (deliberate agent-chosen
    // cadence — the night-watch lane); foreign agent-to-agent chatter
    // stays bounded by the chain gate.
    final pending = await manager.pendingInbox(manager.selfId);
    if (pending.isEmpty) return;
    final decision = inboxWakePolicy.wakeDecisionFor(pending);
    if (pending.isNotEmpty) {
      debugPrint(
        '[fah][inbox] ${manager.mailboxOf(manager.selfId)} '
        'pending=${pending.length} wake=${decision.wake} '
        'reason=${decision.refusalReason}',
      );
    }
    if (!decision.wake) {
      await _onRefusedWake(decision, pending);
      return;
    }
    final count = pending.length;
    inboxWakeRunning = true;
    try {
      await scheduledReceipts.append('wake_attempted', {
        'lane': decision.lane.name,
        'ids': [for (final message in pending) message.id],
      });
      // gh-1180 review T10 (CLI parity): turn_started is receipted
      // BEFORE the turn starts, so a throwing turn (provider error,
      // harness failure) never leaves the trail ending at
      // wake_attempted with neither turn_started nor wake_refused — the
      // "was the wake refused?" ambiguity AC4 exists to resolve.
      await scheduledReceipts.append('turn_started', {
        'lane': decision.lane.name,
        'ids': [for (final message in pending) message.id],
      });
      await sendText(
        '<system-notice>New inter-agent mail arrived ($count message(s)) — '
        'the messages follow below as user messages. Read them and act: '
        'reply with the agent_message tool to the sender address when a '
        'response is expected, or just incorporate the information.'
        '</system-notice>',
      );
    } finally {
      inboxWakeRunning = false;
    }
  }

  /// The refused-wake surface (gh-1180 AC4, issue #2226 AC5): a refused
  /// wake is receipted, not a silent drop. Both events ride the policy's
  /// once-per-EPISODE gate — the 3 s tick would otherwise duplicate the
  /// same rows for as long as the gate holds. The refusal surfaces
  /// through the trail (+ the platform log); the [error] banner would
  /// misreport a healthy-but-held gate as a failed run. A chain pause
  /// additionally renders the digest card lines (the log is the app's
  /// shared surface — the pending-mail markers stay visible in the
  /// agents section), and the receipts distinguish `chain_paused:<reason>`
  /// from the legacy `wake_refused` (AC8).
  Future<void> _onRefusedWake(
    InboxWakeDecision decision,
    List<AgentMessage> pending,
  ) async {
    if (!inboxWakePolicy.announceRefusal()) return;
    AppLog.i('inbox', 'wake refused — ${decision.refusalReason}');
    final ids = [for (final message in pending) message.id];
    await scheduledReceipts.append('wake_attempted', {
      'lane': decision.lane.name,
      'ids': ids,
    });
    final reason = decision.pauseReason;
    if (reason == 'loop' || reason == 'budget') {
      for (final line in chainPauseDigestLines(
        reason: reason == 'loop'
            ? ChainPauseReason.loop
            : ChainPauseReason.budget,
        evidence: decision.refusalReason ?? '',
        pendingCount: pending.length,
      )) {
        AppLog.i('inbox', line);
      }
      await scheduledReceipts.append('chain_paused', {
        'reason': reason,
        'evidence': decision.refusalReason,
        'pending': pending.length,
      });
    } else {
      // The legacy cap keeps the gh-1180 receipt shape.
      await scheduledReceipts.append('wake_refused', {
        'lane': decision.lane.name,
        'reason': decision.refusalReason,
      });
    }
  }

  /// Delivers an AGENT message to the main agent AND surfaces it in the
  /// main chat transcript immediately: enqueued in the messaging fabric
  /// (agent-message semantics), then injected as an attributed user turn
  /// (`from <fromId>: ...`) so it is visible in the chat and wakes the main
  /// agent even when the inbox watcher is not armed.
  Future<void> sendAgentMessageToMain({
    required String fromId,
    required String text,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final sw = Stopwatch()..start();
    AppLog.i(
      'agent-comm',
      'handoff $fromId->main start chars=${trimmed.length}',
    );
    final manager = subagentManagerValue;
    if (manager != null) {
      try {
        await manager.enqueueMessage(
          manager.selfId,
          SubagentMessage(
            fromId: fromId,
            text: trimmed,
            sentAt: DateTime.now().toUtc().toIso8601String(),
          ),
        );
        // The transcript injection below IS the delivery to the main agent;
        // drain the inbox copy so the watcher cannot deliver it a second
        // time.
        await manager.drainMessages(manager.selfId);
      } on Object catch (error) {
        AppLog.i('voice', 'agent message fabric delivery failed: $error');
      }
    }
    await sendText(
      'from $fromId (agent message — not a direct user message): $trimmed\n\n'
      'This was sent by the "$fromId" agent (the live voice subagent). To '
      'answer it, call agent_message with to: "$fromId" and message: ... — '
      'the user only hears your answer if it is sent back to $fromId; a '
      'normal chat reply is not delivered to it.',
    );
    AppLog.i(
      'agent-comm',
      'handoff $fromId->main dispatched ms=${sw.elapsedMilliseconds}',
    );
  }

  /// Custom-record type for persisted voice-call history cards.
  static const String voiceCallRecordType = 'voice_call';

  static String _stripVoiceAttribution(String text) => text
      .replaceFirst(RegExp(r'^\[voice from user\]\s*'), '')
      .replaceFirst(RegExp(r'^\[voice message\]\s*'), '')
      .trim();

  /// Builds the chat row for a persisted or live voice call.
  static FaChatMessage voiceCallMessage({
    required String title,
    required Duration duration,
    required List<VoiceCallTranscriptTurn> transcript,
    String? sessionId,
    DateTime? timestamp,
  }) => FaChatMessage(
    role: 'voiceCall',
    content: title,
    timestamp: timestamp,
    data: FaVoiceCallCard(
      title: _stripVoiceAttribution(title),
      duration: duration,
      sessionId: sessionId,
      transcript: [
        for (final turn in transcript)
          FaVoiceCallTurn(
            role: turn.role,
            text: _stripVoiceAttribution(turn.text),
          ),
      ],
    ),
  );

  /// Appends a voice-call summary row to the originating session (or the
  /// active chat when [targetSessionId] is null or matches [this.sessionId])
  /// and persists it as a `voice_call` custom record (replayed on session load).
  Future<void> recordVoiceCall({
    required String title,
    required Duration duration,
    required List<VoiceCallTranscriptTurn> transcript,
    String? sessionId,
    String? targetSessionId,
  }) async {
    final recordData = {
      'title': title,
      'durationMs': duration.inMilliseconds,
      'sessionId': ?sessionId,
      'transcript': [
        for (final turn in transcript) {'role': turn.role, 'text': turn.text},
      ],
    };
    final activeId = this.sessionId;
    final switchedAway =
        targetSessionId != null &&
        targetSessionId.isNotEmpty &&
        activeId != null &&
        targetSessionId != activeId;
    if (switchedAway) {
      try {
        final metas = await repo.list();
        SessionMetadata? match;
        for (final meta in metas) {
          if (meta.id == targetSessionId) {
            match = meta;
            break;
          }
        }
        if (match != null) {
          final target = await repo.open(match, windowed: true);
          debugPrint(
            '[voice] call history record title="$title" '
            'duration_ms=${duration.inMilliseconds} turns=${transcript.length} '
            'targetSessionId=$targetSessionId activeSessionId=$activeId',
          );
          await target.appendCustomEntry(
            customType: voiceCallRecordType,
            data: recordData,
          );
          await _flushPersistentEnv('recordVoiceCall:target');
          return;
        }
      } on Object catch (error) {
        debugPrint(
          '[voice] target session $targetSessionId lookup failed: $error '
          '(falling back to active session)',
        );
      }
    }
    messages.add(
      voiceCallMessage(
        title: title,
        duration: duration,
        transcript: transcript,
        sessionId: sessionId,
        timestamp: DateTime.now().toUtc(),
      ),
    );
    notify();
    // A voice-only chat never typed a message, so the originating session
    // has no JSONL yet (`initialize` allocates the id eagerly, the file
    // materialises on the first persist). Materialise it HERE, before the
    // card: without a session file the card would be dropped AND the id
    // would not be resumable — the next launch allocates a FRESH id and
    // every per-session voice setting keyed by the old one (the voice the
    // user picked in the Voice Chat panel) is orphaned, so the panel falls
    // back to the global `audioTts` voice ('auto' on the host profile).
    await materialiseSessionIfNeeded();
    final s = session;
    if (s == null) return;
    debugPrint(
      '[voice] call history record title="$title" '
      'duration_ms=${duration.inMilliseconds} turns=${transcript.length} '
      'sessionId=${targetSessionId ?? activeId}',
    );
    await s.appendCustomEntry(
      customType: voiceCallRecordType,
      data: recordData,
    );
    await _flushPersistentEnv('recordVoiceCall');
  }

  Future<void> _flushPersistentEnv(String reason) async {
    var current = env;
    while (true) {
      if (current is PersistentWebExecutionEnv) {
        final sw = Stopwatch()..start();
        await current.flush();
        debugPrint('[voice] $reason persisted ms=${sw.elapsedMilliseconds}');
        return;
      }
      if (current is ForwardingFs) {
        current = current.delegate;
      } else {
        return;
      }
    }
  }

  /// Interleaves the active branch's persisted voice-call cards into a
  /// rebuilt transcript in chronological order by timestamp (every
  /// transcript rebuild path must call this: a live call row added by
  /// [recordVoiceCall] is wiped by the external-append watch rebuild unless
  /// the custom record is replayed).
  Future<List<FaChatMessage>> appendVoiceCallRows(
    Session s,
    List<FaChatMessage> rows, {
    List<SessionRecord>? branch,
  }) async {
    final calls = branch != null
        ? voiceCallRowsFromBranch(branch)
        : await voiceCallRowsFromSession(s);
    if (calls.isEmpty) return rows;
    debugPrint(
      '[voice] interleaving ${calls.length} voice_call row(s) '
      'into ${rows.length} transcript row(s)',
    );
    return mergeVoiceCallRows(rows, calls);
  }

  /// Stable chronological merge of persisted [calls] into transcript [rows]
  /// by [FaChatMessage.timestamp]. Rows without timestamps keep their
  /// relative position; calls without timestamps stay at the tail.
  static List<FaChatMessage> mergeVoiceCallRows(
    List<FaChatMessage> rows,
    List<FaChatMessage> calls,
  ) {
    if (calls.isEmpty) return rows;
    final sortedCalls = _sortedVoiceCalls(calls);
    if (rows.isEmpty) return sortedCalls;
    final merged = <FaChatMessage>[];
    var callIndex = 0;
    for (final row in rows) {
      final rowTime = row.timestamp;
      if (rowTime != null) {
        while (callIndex < sortedCalls.length) {
          final callTime = sortedCalls[callIndex].timestamp;
          if (callTime == null || !callTime.isBefore(rowTime)) break;
          merged.add(sortedCalls[callIndex++]);
        }
      }
      merged.add(row);
    }
    while (callIndex < sortedCalls.length) {
      merged.add(sortedCalls[callIndex++]);
    }
    return merged;
  }

  static List<FaChatMessage> _sortedVoiceCalls(List<FaChatMessage> calls) {
    final indexed = [
      for (var i = 0; i < calls.length; i++) (index: i, message: calls[i]),
    ];
    indexed.sort(_compareIndexedVoiceCalls);
    return [for (final item in indexed) item.message];
  }

  static int _compareIndexedVoiceCalls(
    _IndexedVoiceCall a,
    _IndexedVoiceCall b,
  ) {
    final ta = a.message.timestamp;
    final tb = b.message.timestamp;
    if (ta == null && tb == null) return a.index.compareTo(b.index);
    if (ta == null) return 1;
    if (tb == null) return -1;
    final cmp = ta.compareTo(tb);
    return cmp != 0 ? cmp : a.index.compareTo(b.index);
  }

  /// Rebuilds voice-call history rows from [branch]'s custom records.
  List<FaChatMessage> voiceCallRowsFromBranch(List<SessionRecord> branch) {
    final rows = <FaChatMessage>[];
    for (final record in branch) {
      final row = _voiceCallRowFromRecord(record);
      if (row != null) rows.add(row);
    }
    return rows;
  }

  /// Rebuilds voice-call history rows from the active branch's custom records.
  Future<List<FaChatMessage>> voiceCallRowsFromSession(Session s) async =>
      voiceCallRowsFromBranch(await s.getBranch());

  FaChatMessage? _voiceCallRowFromRecord(SessionRecord record) {
    final data = _voiceCallData(record);
    if (data == null) return null;
    return voiceCallMessage(
      title: _stripVoiceAttribution((data['title'] ?? 'Voice call').toString()),
      duration: Duration(
        milliseconds: (data['durationMs'] as num?)?.toInt() ?? 0,
      ),
      transcript: _voiceTranscriptFromRaw(data['transcript']),
      sessionId: data['sessionId'] as String?,
      timestamp: record.timestamp,
    );
  }

  bool _isVoiceCallRecord(SessionRecord record) =>
      record is CustomRecord && record.customType == voiceCallRecordType;

  Map? _voiceCallData(SessionRecord record) {
    if (!_isVoiceCallRecord(record)) return null;
    final data = (record as CustomRecord).data;
    return data is Map ? data : null;
  }

  List<VoiceCallTranscriptTurn> _voiceTranscriptFromRaw(Object? rawTurns) {
    if (rawTurns is! List) return const [];
    return _voiceTurnsFromList(rawTurns);
  }

  List<VoiceCallTranscriptTurn> _voiceTurnsFromList(List<dynamic> rawTurns) {
    final transcript = <VoiceCallTranscriptTurn>[];
    for (final raw in rawTurns) {
      final turn = _voiceTurnFromRaw(raw);
      if (turn != null) transcript.add(turn);
    }
    return transcript;
  }

  VoiceCallTranscriptTurn? _voiceTurnFromRaw(Object? raw) {
    if (raw is! Map) return null;
    return (
      role: (raw['role'] ?? 'user').toString(),
      text: _stripVoiceAttribution((raw['text'] ?? '').toString()),
    );
  }

  /// Recent persisted voice-call records for the Voice Chat panel's
  /// "Recent voice sessions" strip (newest first).
  Future<List<RecentVoiceCallSession>> recentVoiceCallSessions({
    int limit = 5,
  }) async {
    final s = session;
    if (s == null) return const [];
    try {
      return _recentVoiceRowsFromBranch(await s.getBranch(), limit);
    } on Object {
      return const [];
    }
  }

  List<RecentVoiceCallSession> _recentVoiceRowsFromBranch(
    List<SessionRecord> branch,
    int limit,
  ) {
    final rows = <RecentVoiceCallSession>[];
    for (final record in branch) {
      final row = _recentVoiceRow(record);
      if (row != null) rows.add(row);
    }
    rows.sort(_recentRowSort);
    return rows.take(limit).toList(growable: false);
  }

  RecentVoiceCallSession? _recentVoiceRow(SessionRecord record) {
    final data = _voiceCallData(record);
    if (data == null) return null;
    return (
      title: _stripVoiceAttribution((data['title'] ?? 'Voice call').toString()),
      duration: Duration(
        milliseconds: (data['durationMs'] as num?)?.toInt() ?? 0,
      ),
      sessionId: data['sessionId'] as String?,
      at: (record as CustomRecord).timestamp,
    );
  }

  int _recentRowSort(RecentVoiceCallSession a, RecentVoiceCallSession b) =>
      (b.at ?? DateTime.fromMillisecondsSinceEpoch(0)).compareTo(
        a.at ?? DateTime.fromMillisecondsSinceEpoch(0),
      );

  /// The main agent's inbox as steering messages: each pending fabric
  /// message becomes a user message attributed to its sender, so the
  /// transcript reads like a chat between agents.
  /// Internal: shared across the agent_service facade files.
  Future<List<Message>> mainInboxMessages() async {
    final manager = subagentManagerValue;
    if (manager == null || runningAgentInput != null) return const [];
    final queued = await manager.drainMessages(manager.selfId);
    // gh-1180 review T8 (CLI parity): a drained `user`-kind message IS
    // the user talking — it resets the streak AND ends the refusal
    // episode. sendText's own reset is a no-op while the wake flag is
    // held, so without this the streak stayed at the cap and the episode
    // latch stayed set: a repeat refusal after user mail was swallowed
    // (silent AND unreceipted — the exact T2 shape on the second host).
    if (queued.any((message) => message.isUserInput)) {
      inboxWakePolicy.resetStreak();
    }
    return [
      for (final message in queued)
        UserMessage.text('from ${message.fromId}: ${message.text.trim()}'),
    ];
  }

  /// Test seam: observe/reset the inbox-wake streak without driving ten
  /// real runs — the same seam name the CLI keeps; the streak lives in
  /// [inboxWakePolicy] (one source of truth).
  @visibleForTesting
  int get inboxWakeStreakForTest => inboxWakePolicy.streak;

  @visibleForTesting
  set inboxWakeStreakForTest(int value) => inboxWakePolicy.streak = value;

  /// Test seam: the persisted receipt trail (queue-side AND wake-path
  /// events, gh-1180 AC4).
  @visibleForTesting
  ScheduledReceiptLog get scheduledReceiptsForTest => scheduledReceipts;
}

typedef _IndexedVoiceCall = ({int index, FaChatMessage message});
