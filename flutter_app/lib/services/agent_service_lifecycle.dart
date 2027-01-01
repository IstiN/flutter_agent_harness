// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'app_log.dart';
import 'agent_service_connection_guard.dart';
import 'agent_service_office_readiness.dart';

import 'package:fa/apps/dynamic_messages.dart';
import 'agent_service.dart';
import 'agent_service_events.dart';

/// Session-lifecycle internals of [AgentService]: the error clearing,
/// the service teardown behind [AgentService.dispose] (everything but
/// the `super.dispose()` call, which must stay on the class — an
/// extension has no super), the trajectory-ledger rebuild, and the
/// dynamic-widget / request-capture record flushes that ride the
/// persist pass. The state fields they drive stay on the class (same
/// library).
extension AgentServiceLifecycle on AgentService {
  /// Internal: shared across the agent_service facade files.
  void clearError() {
    if (error != null) {
      error = null;
      notify();
    }
  }

  /// Internal: shared across the agent_service facade files.
  String shortArgs(Map<String, dynamic> args) {
    final encoded = jsonEncode(args);
    if (encoded.length <= 80) return encoded;
    return '${encoded.substring(0, 80)}...';
  }

  /// Persists presented dynamic messages as `dynamic_widget` custom
  /// records (the replay source; see [DynamicMessagesService.adoptBranch]).
  /// Internal: shared across the agent_service facade files.
  Future<void> flushDynamicWidgets(Session session) async {
    for (final data in dynamicMessages.drainRecordPayloads()) {
      await session.appendCustomEntry(
        customType: DynamicMessagesService.recordType,
        data: data,
      );
    }
  }

  /// Writes every buffered request-capture record as context-omitted
  /// CustomRecords, in chain order (blobs first, summary last — the replay
  /// walk expects the summary as the step's predecessor). // ponytail: N
  /// buffered requests flush as one batch — the replay walk keys by chain
  /// position, so a throttled multi-request burst can coalesce onto one
  /// step; per-request keys if that matters.
  /// Internal: shared across the agent_service facade files.
  Future<void> flushRequestSummaries(Session session) async {
    if (!trajectoryEnabled) {
      pendingRequestRecords.clear();
      return;
    }
    if (pendingRequestRecords.isEmpty) return;
    final pending = List.of(pendingRequestRecords);
    pendingRequestRecords.clear();
    for (final (:customType, :data) in pending) {
      if (customType == pendingModelChangeMarker) {
        // Issue #440: the System row for this request-context version —
        // a real ModelChangeRecord through the same session API the
        // model-switch flow uses, so replay projects the row the
        // following summary stamps (F7a). Never a custom record.
        await session.appendModelChange(
          provider: agent.state.model.provider,
          modelId: agent.state.model.id,
        );
        continue;
      }
      await session.appendCustomEntry(customType: customType, data: data);
    }
  }

  /// Rebuilds the trajectory ledger from the active session branch
  /// (session open/switch/external reload); windowed callers pass the
  /// VIEW branch so paged-in history feeds the ledger without a storage
  /// walk.
  Future<void> rebuildTrajectory({List<SessionRecord>? records}) async {
    if (!trajectoryEnabled) {
      trajectoryFeed.reset();
      return;
    }
    final session = this.session;
    if (session == null) return;
    final gen = loadGeneration;
    trajectoryFeed.reset();
    final sw = Stopwatch()..start();
    final branch = records ?? await session.getBranch();
    if (gen != loadGeneration || !identical(session, this.session)) return;
    // One bulk snapshot (issue #262): the whole backfill is synchronous
    // O(n) work — no intermediate snapshots exist to render, and the old
    // per-append materialization was the O(n²) open stall. With no awaits
    // inside, the fold is atomic for the event loop: a generation bump or
    // session swap lands either fully before or fully after it (the #199
    // E1 guard, now checked around the single synchronous block).
    trajectoryFeed.appendAll(branch);
    AppLog.i(
      'trajectory',
      'backfill: ${branch.length} records, '
          '${trajectoryFeed.latest.records.length} rows in '
          '${sw.elapsedMilliseconds}ms',
    );
  }

  /// Internal: shared across the agent_service facade files.
  TrajectoryBlobPersister trajectoryBlobPersisterFor() {
    final session = this.session;
    final existing = trajectoryBlobPersister;
    // Same session (or the session materialised after the first capture
    // — the null→real transition must ADOPT, not reset: the seen-hash
    // state implements the #385 blob dedup and the #440 model-change
    // dedup, and wiping it once per session re-persisted known blobs and
    // appended a second model_change for an unchanged version).
    if (existing != null &&
        (trajectoryBlobPersisterSession == null ||
            identical(trajectoryBlobPersisterSession, session))) {
      trajectoryBlobPersisterSession = session;
      return existing;
    }
    final persister = TrajectoryBlobPersister(
      redactText: redactionPipeline?.redact,
    );
    trajectoryBlobPersister = persister;
    trajectoryBlobPersisterSession = session;
    return persister;
  }

  /// The gh-1745 request-blob store, built lazily over the service's env
  /// (the session files live on the same filesystem, so the blob dir
  /// resolves next to the project's `.fah`). Null when spilling is
  /// disabled — the legacy inline persistence applies.
  TrajectoryRequestBlobStore? requestBlobStoreFor() {
    if (!trajectoryEnabled || !trajectoryRequestBlobs) return null;
    return requestBlobStore ??= TrajectoryRequestBlobStore(
      env: env,
      sessionId: () => session?.cachedId,
      // gh-2764 (AC8): process-unique blob names (the app may coexist
      // with a CLI writer on the same session directory).
      bootId: FileSessionLeaseStore.newBootId(),
      maxBytes: trajectoryRequestBlobMaxBytes,
      ttlDays: trajectoryRequestBlobTtlDays,
    );
  }

  /// Whether a provider add/connect flow is latched (gh-1044 I1/AC6).
  bool get providerAddFlowInProgress => providerAddFlowDepth > 0;

  /// Whether a `reconfigure` from outside an add-provider flow is
  /// currently refused (the gh-1044 I1 latch): shared by the base
  /// [reconfigure] and subclass overrides (the extension relay) so the
  /// refusal rule exists in exactly one shape.
  bool reconfigureRefusedByAddFlow(bool fromProviderAddFlow) =>
      providerAddFlowDepth > 0 && !fromProviderAddFlow;

  /// Marks a provider add/connect flow start (see [reconfigure]'s
  /// `fromProviderAddFlow`).
  void beginProviderAddFlow() {
    providerAddFlowDepth++;
    // gh-2796 AC9: latch entry/exit is observable with its depth — the
    // incident's "every apply refused" state must be attributable to the
    // flow that held the latch.
    debugPrint(
      '[Fa] provider add flow latch: enter depth=$providerAddFlowDepth',
    );
  }

  /// Marks a provider add/connect flow end.
  void endProviderAddFlow() {
    if (providerAddFlowDepth > 0) providerAddFlowDepth--;
    debugPrint(
      '[Fa] provider add flow latch: exit depth=$providerAddFlowDepth',
    );
  }

  /// The service teardown behind [AgentService.dispose]: everything
  /// except the `super.dispose()` call, which must stay on the class
  /// (an extension has no super). Extracted with the rest of the
  /// lifecycle internals so the main file stays under the line cap.
  /// Internal: shared across the agent_service facade files.
  void disposeService() {
    if (identical(AgentService.maybeCurrent, this)) {
      AgentService.maybeCurrent = null;
    }
    disposed = true;
    inspectImageToolGeneration++;
    // Drop the sleep-prevention assertion (issue #325): best-effort and
    // fire-and-forget — dispose stays synchronous.
    unawaited(powerAssertion?.release());
    // Disposing the service cancels an in-flight run: the agent's idle
    // watchdog would otherwise outlive the host by minutes (and wedge
    // widget tests' fake_async invariants on a pending timer).
    agent.abort();
    agentNetworkValue?.dispose();
    compactExpand?.dispose();
    if (subagentManagerValue != null) scheduledMessages.dispose();
    inboxWatchTimer?.cancel();
    unawaited(taskCompletionsSub?.cancel());
    // gh-1164 Part B: the JS-app error channel subscription dies with
    // the service — a disposed session must never turn a notice.
    unawaited(jsAppErrorSub?.cancel());
    // gh-2653: the Office readiness watch dies with the service — a
    // disposed session must never install a tool family.
    cancelOfficeReadinessWatch();
    idleWatchdog?.cancel();
    liveActivityEndTimer?.cancel();
    sessionWatchTimer?.cancel();
    sessionKeys?.removeListener(reconcileSessionKeySecrets);
    sessionKeys?.removeListener(syncInspectImageTool);
    mediaModelsStore?.removeListener(syncInspectImageTool);
    bootProviderRegistry?.removeListener(applyLinkedProvider);
    bootProviderRegistry?.removeListener(syncInspectImageTool);
    fsRevision.dispose();
    externalSessionRevision.dispose();
    detachTrajectorySettingsStore();
    trajectoryFeed.dispose();
    dynamicMessages.dispose();
    // Issue #1889 lifecycle: a disposed service must not keep feeding a
    // dead notifier from the process-wide seam — disarm OUR closure only
    // (a newer service's arming stays armed), then drop the notifier.
    if (identical(imageDropReportNotice, armedImageDropReporter)) {
      imageDropReportNotice = null;
    }
    armedImageDropReporter = null;
    chatImageNotice.dispose();
  }
}
