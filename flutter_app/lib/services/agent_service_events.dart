// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Part of agent_service.dart: the agent-event handling member of
// [AgentService] lives here so the main file stays under the 2800-line
// guard. Same library, so private members resolve; notifications go
// through `notify()` (`notifyListeners` is @protected, callable only
// inside the class).
//
// The full agent-event switch: streaming deltas, transcript tiles
// (assistant/thinking/tool/system/widget), the dynamic-message marker
// splice, Live Activity status, idle watchdog rearming, end-of-run
// persistence + auto-compaction + queued-run continuation.

import 'dart:async';
import 'dart:collection';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'app_log.dart';

import 'package:fa/apps/dynamic_messages.dart';

import 'agent_service.dart';
import 'agent_service_transcript.dart';

/// Internal marker in `pendingRequestRecords`: the flush turns it into
/// a real `ModelChangeRecord` (issue #440) — the System row the request
/// summary that follows on the chain stamps with the blob pointers (F7a).
/// Never passed to `appendCustomEntry`.
const String pendingModelChangeMarker = '_pending_model_change';

/// Per-kind handlers for [AgentServiceEvents.onAgentEvent] (issue
/// #486). Unmapped kinds — the family's transport-only events — stay
/// the historic no-op. Top-level because extensions cannot carry
/// instance fields, and so the one-line adapters never count against
/// any method's complexity.
final Map<Type, Future<void> Function(AgentService, AgentEvent, CancelToken)>
_agentEventHandlers = {
  AgentStartEvent: (service, _, _) async => service._onAgentStart(),
  TurnStartEvent: (service, _, _) async => service._onTurnStart(),
  MessageUpdateEvent: (service, event, _) async => service._onMessageUpdate(
    (event as MessageUpdateEvent).assistantMessageEvent,
  ),
  MessageEndEvent: (service, event, _) async =>
      service._onMessageEnd((event as MessageEndEvent).message),
  SteeringInterruptAbortEvent: (service, _, _) async =>
      service._onSteeringInterruptAbort(),
  ToolExecutionStartEvent: (service, event, _) async {
    final start = event as ToolExecutionStartEvent;
    return service._onToolExecutionStart(start.toolName, start.args);
  },
  ToolExecutionEndEvent: (service, event, _) async {
    final end = event as ToolExecutionEndEvent;
    return service._onToolExecutionEnd(
      toolName: end.toolName,
      result: end.result,
      isError: end.isError,
    );
  },
  ModelRequestEvent: (service, event, _) =>
      service._persistModelRequest(event as ModelRequestEvent),
  ToolPairingRepairEvent: (service, event, _) async =>
      service._onToolPairingRepair(event as ToolPairingRepairEvent),
  AgentEndEvent: (service, _, _) => service._onAgentEnd(),
};

extension AgentServiceEvents on AgentService {
  /// Internal: shared across the agent_service facade files.
  Future<void> onAgentEvent(AgentEvent event, CancelToken cancelToken) async {
    // Any event proves the run is alive — rearm the idle watchdog.
    if (event is! AgentEndEvent) armIdleWatchdog();
    if (trajectoryEnabled) trajectoryFeed.applyEvent(event);
    // Event-kind dispatch (issue #486): one handler per kind; the sealed
    // AgentEvent family keeps the table exact (no subclasses), unknown
    // kinds stay no-ops.
    await _agentEventHandlers[event.runtimeType]?.call(
      this,
      event,
      cancelToken,
    );
  }

  /// gh-1449 AC6: persist a batch of FIRST-TIME orphan notes as the
  /// hidden `orphan_report` record — the resume seed (see loadSession).
  /// Re-drops of already-reported orphans write nothing.
  /// Redaction note: the keys are canonical tool-call ids/timestamps
  /// (no user content), so unlike the CLI path this write skips the
  /// redaction pipeline on purpose.
  void _onToolPairingRepair(ToolPairingRepairEvent event) {
    final session = this.session;
    if (event.report.notedOrphanKeys.isEmpty || session == null) return;
    unawaited(
      session
          .appendCustomEntry(
            customType: orphanReportRecordType,
            data: orphanReportRecordData(event.report.notedOrphanKeys.toSet()),
          )
          // A failed append must stay diagnosable: the batch is never
          // persisted, and the next open would re-report the orphans it
          // "already reported" with nothing pointing at the cause.
          .then(
            (_) {},
            onError: (Object e) {
              AppLog.i('persist', 'orphan_report append failed: $e');
            },
          ),
    );
  }

  /// Run start: fresh streaming state, steering ledger and a fresh
  /// dynamic-message budget (the cap is per agent turn, host-enforced).
  void _onAgentStart() {
    isStreaming = true;
    currentAssistantMessage = null;
    inFlightToolRows.clear();
    turnStartCount = 0;
    pendingSteerTexts.clear();
    steeringAbortPending = false;
    dynamicMessages.onRunStart();
    notify();
  }

  /// Continuation turns (steering injected mid-run) start with a second
  /// TurnStartEvent; clear the pending banner now so it doesn't outlive
  /// the injected user messages.
  void _onTurnStart() {
    if (turnStartCount > 0 && pendingSteerTexts.isNotEmpty) {
      pendingSteerTexts.clear();
      notify();
    }
    turnStartCount++;
  }

  /// The loop's own steering interrupt aborted the in-flight provider
  /// attempt (issue #1923): the aborted stop that follows is not a failure
  /// — flag it so [finalizeAssistant] skips the aborted error.
  void _onSteeringInterruptAbort() {
    steeringAbortPending = true;
  }

  void _onMessageUpdate(AssistantMessageEvent assistantMessageEvent) {
    if (assistantMessageEvent is TextDeltaEvent) {
      _appendAssistantDelta(assistantMessageEvent.delta);
    } else if (assistantMessageEvent is ThinkingDeltaEvent) {
      _appendThinkingDelta(assistantMessageEvent.delta);
    }
  }

  void _onMessageEnd(Message message) {
    if (message is UserMessage) {
      // User messages (initial prompts and injected steering) reach the
      // transcript through the agent loop so ordering matches the context.
      messages.add(toChatMessage(message));
      // If this text was shown as pending while the agent was busy, drop
      // it from the banner now that it is in the live transcript.
      final text = _userMessageText(message);
      if (text != null) pendingSteerTexts.remove(text);
      notify();
    } else if (message is AssistantMessage) {
      finalizeAssistant(message);
    }
    persistSoon();
  }

  /// Tool calls can run long (builds, installs) without producing agent
  /// events — the idle watchdog must not fire during them.
  void _onToolExecutionStart(String toolName, Map<String, dynamic> args) {
    activeToolCalls++;
    // The activity tile is an unpersisted live row: tracked so a mid-run
    // view rebuild (jump-to-tail) can re-append it instead of dropping
    // the in-flight tool from the transcript (review -Fl1).
    final row = FahChatMessage(
      role: 'system',
      content: '[$toolName] ${shortArgs(args)}',
    );
    inFlightToolRows.add((toolName: toolName, row: row));
    messages.add(row);
    pushLiveActivityStatus();
    notify();
  }

  void _onToolExecutionEnd({
    required String toolName,
    required ToolExecutionResult result,
    required bool isError,
  }) {
    activeToolCalls--;
    armIdleWatchdog();
    // The activity tile landed (its result tile follows); stop tracking
    // it as in-flight. First match = call order per tool name.
    final inFlight = inFlightToolRows.indexWhere((e) => e.toolName == toolName);
    if (inFlight >= 0) inFlightToolRows.removeAt(inFlight);
    if (AgentService.kMutatingToolNames.contains(toolName)) {
      // "Hook" for file-watching UI: the agent may have changed files.
      fsRevision.value++;
    }
    persistSoon();
    final text = result.content
        .whereType<TextContent>()
        .map((b) => b.text)
        .join('\n');
    messages.add(
      FahChatMessage(
        role: 'tool',
        content: text,
        toolName: toolName,
        isError: isError,
      ),
    );
    // A dynamic message presented by this tool call renders directly
    // under its result tile (presentation order = call order).
    if (toolName == 'dynamic_message') {
      final presented = dynamicMessages.takePendingMarker();
      if (presented != null) {
        messages.add(
          FahChatMessage(
            role: DynamicMessagesService.markerRole,
            content: presented.title,
            data: presented.id,
          ),
        );
        // The ✦ sheet's jump-to-message targets `msg-<index>` rows.
        presented.markerIndex = messages.length - 1;
      }
    }
    pushLiveActivityStatus();
    notify();
  }

  /// Run end: stop streaming, cancel the idle watchdog, persist the
  /// transcript (best effort), auto-compact + resume an over-window
  /// interrupted turn, then start a queued run if any.
  Future<void> _onAgentEnd() async {
    idleWatchdog?.cancel();
    isStreaming = false;
    currentAssistantMessage = null;
    notify();
    // Session persistence is best effort: a failed append must not
    // propagate back into the agent's event plumbing (a throwing
    // listener re-enters the loop's failure path, duplicates the
    // failure events, and escapes the run as an unhandled error).
    //
    // `persist()` is single-flight: the finalizer either runs the pass
    // itself or joins the in-flight drain (which re-runs any state that
    // landed mid-sweep). It resolves only when every persist-worthy
    // change so far is on disk, so when this returns the transcript is
    // fully written and the idle boundary (`waitForIdle`) can't overtake
    // a pending append (issue #1102).
    try {
      await persist();
    } on Object {
      // The transcript stays in memory; the next run retries the
      // missed appends (see persistedCount).
    }
    // GOAL #2394 (D9): the post-run call runs under the `compacting`
    // gate — a prompt sent meanwhile waits for it. gh-2554 AC4: the gate
    // flips are notified so the status row shows `Compacting history…`
    // while the engine runs and drops it the frame the run settles
    // (completion OR failure — the in-chat notice is the error surface).
    // `gate.run` registers synchronously, so the notify right after the
    // call sees the row on, and the awaited future resumes after the
    // gate cleared, so the trailing notify sees it off.
    final compactionRun = handOverTrigger.gate.run(
      () => maybeAutoCompact(postRun: true),
    );
    notify();
    late final bool compacted;
    try {
      compacted = await compactionRun;
    } finally {
      notify();
    }
    // The loop's over-window guard stopped the run: once the
    // post-run compaction freed the window, continue the interrupted
    // turn on its own (once per user text) instead of idling with an
    // error — a live session that hit the guard mid-task (200676/200k
    // on glm) used to sit dead until a manual "continue".
    final lastMessage = agent.state.messages.lastOrNull;
    if (!overWindowAutoResumed &&
        compacted &&
        lastMessage is AssistantMessage &&
        isContextWindowExhaustedError(lastMessage.errorMessage)) {
      overWindowAutoResumed = true;
      Future(
        () => runWithTimeout(
          () => agent.prompt(AgentService.overWindowContinuationNotice),
        ),
      );
    }
    // Steering/follow-up messages queued during the run get their own
    // run once this lifecycle fully finished — also after a manual
    // stop, so a queued message never silently dies in the transcript.
    if (agent.hasQueuedMessages()) {
      Future(() => runWithTimeout(() => agent.continueRun()));
    }
  }

  /// Extracts the textual content of a [UserMessage] for matching against
  /// [pendingSteerTexts]. Returns `null` for empty or non-text messages.
  String? _userMessageText(UserMessage message) {
    final content = message.content;
    if (content is String) {
      return content.isEmpty ? null : content;
    }
    final text = (content as List<ContentBlock>)
        .whereType<TextContent>()
        .map((b) => b.text)
        .join('\n');
    return text.isEmpty ? null : text;
  }

  /// Buffers the outbound-request capture for the next persist pass. The
  /// pass serializes through the same writer as message appends and flushes
  /// records right before their assistant message, so the request summary
  /// stays ahead of it on the record chain (the replay walk expects that).
  ///
  /// gh-1745: the heavy half of the capture (per-message previews/block
  /// texts, the raw wire dump) spills into the session's request-blob dir
  /// first; the buffered `model_request_summary` keeps lightweight
  /// metadata plus the spill pointer. A failed (or killed-switch) spill
  /// falls back to the legacy inline persistence.
  Future<void> _persistModelRequest(ModelRequestEvent event) async {
    if (!trajectoryEnabled) return;
    final persister = trajectoryBlobPersisterFor();
    // Issue #440: a new request-context version lands a `model_change`
    // ahead of its blob/summary records (content-addressed, once per
    // version run — the app twin of the CLI's model-change rows).
    if (persister.shouldAppendModelChange(event.detail)) {
      pendingRequestRecords.add((
        customType: pendingModelChangeMarker,
        data: const {},
      ));
    }
    var detail = event.detail;
    var rawWireDump = event.rawWireDump;
    final store = requestBlobStoreFor();
    if (store != null) {
      final spill = await store.write(
        detail: event.detail,
        rawWireDump: event.rawWireDump,
        redactWireDump: redactionPipeline?.redact,
      );
      if (spill != null) {
        detail = stripTrajectoryRequestDetail(
          event.detail,
          spillFile: spill.file,
          wireDumpHash: spill.wireDumpHash,
        );
        rawWireDump = null;
      }
    }
    pendingRequestRecords.addAll(
      persister.recordsFor(
        detail,
        promptBlob: event.promptBlob,
        manifestBlob: event.manifestBlob,
        rawWireDump: rawWireDump,
      ),
    );
  }

  void _appendAssistantDelta(String delta) {
    var target = currentAssistantMessage;
    if (target == null) {
      target = FahChatMessage(role: 'assistant', content: '');
      currentAssistantMessage = target;
      messages.add(target);
      // The status line flips to "writing…" — update the Live Activity.
      pushLiveActivityStatus();
    }
    // gh-2472: the delta routes through the echo-hygiene filter FIRST —
    // a model-facing `m<N> ` record tag at a line start (its bytes split
    // across deltas included) never accumulates into the live bubble.
    final sanitized = recordTagEcho.push(delta);
    if (sanitized.isEmpty) return;
    target.content += sanitized;
    notify(tailUpdate: true);
  }

  void _appendThinkingDelta(String delta) {
    var target = currentThinkingMessage;
    if (target == null) {
      target = FahChatMessage(role: 'thinking', content: '');
      currentThinkingMessage = target;
      messages.add(target);
      // The status line flips to "thinking…" — update the Live Activity.
      pushLiveActivityStatus();
    }
    target.content += delta;
    notify(tailUpdate: true);
  }
}
