// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// Stand-in backend for widget tests: satisfies the full [FaChatService]
/// surface with no-ops and feeds the trajectory ledger through a real
/// [TrajectoryServiceFeed] (available as [feed]).
class FakeChatService extends ChangeNotifier implements FaChatService {
  final TrajectoryServiceFeed feed = TrajectoryServiceFeed();

  @override
  Stream<TrajectorySnapshot> get trajectory => feed.stream;

  /// Settable hidden-range resolver (issue #385 F4) — tests assign this
  /// to exercise the drill-in tab; null hides it.
  @override
  Future<List<TrajectoryHiddenRecordPreview>> Function(
    TrajectoryCompactedRecord record,
  )?
  resolveHiddenRecords;
  @override
  List<FaChatMessage> get messages => const [];
  @override
  ExecutionEnv? get sandboxEnv => null;
  @override
  bool get isStreaming => false;

  /// Settable compaction flag (gh-2554 AC4) — the status-label tests
  /// flip it to drive the `Compacting history…` row.
  @override
  bool get isCompacting => compacting;
  bool compacting = false;

  /// Settable reveal resolver (gh-2554 AC3) — the expand-control tests
  /// assign this; null keeps the unavailable note path.
  @override
  Future<List<FaChatMessage>?> Function(FaChatExpandControl control)?
  expandCompactionRange;
  @override
  String? get error => null;
  @override
  List<String> get pendingSteerTexts => const [];
  @override
  Future<void> sendText(String text) async {}
  @override
  Future<void> sendAttachments({
    required List<FaStagedAttachment> attachments,
    String text = '',
  }) async {}

  /// Files handed to [stageAttachment], in order — drop/paste tests assert
  /// against this log.
  final List<({String name, Uint8List bytes})> stagedCalls = [];
  @override
  Future<String> stageAttachment({
    required String name,
    required Uint8List bytes,
  }) async {
    stagedCalls.add((name: name, bytes: bytes));
    return name;
  }

  @override
  Future<void> discardStagedAttachment(String path) async {}
  @override
  void abort() {}
  @override
  String transcriptMarkdown() => '';
  @override
  int? get historyAboveCount => 0;
  @override
  String? historyLoadError;
  int loadOlderHistoryCalls = 0;
  @override
  Future<void> loadOlderHistory() async {
    loadOlderHistoryCalls++;
  }

  @override
  bool get historyLoading => false;
  @override
  int? get historyTotalCount => null;

  /// Set by tests to drive the "Load newer" banner.
  bool hasNewer = false;
  @override
  bool get historyHasNewer => hasNewer;
  @override
  int? get historyBelowCount => 0;
  int loadNewerHistoryCalls = 0;
  @override
  Future<void> loadNewerHistory() async {
    loadNewerHistoryCalls++;
  }

  @override
  Future<bool> jumpToMessage(String messageId) async {
    final index = int.tryParse(messageId.replaceFirst('msg-', ''));
    return index != null && index >= 0 && index < messages.length;
  }

  @override
  void Function(String messageId)? get scrollToMessageHandler => null;
  @override
  set scrollToMessageHandler(void Function(String messageId)? handler) {}
  @override
  ApprovalPrompt? approvalPromptHandler;
  @override
  AskCallback? askHandler;
  @override
  RequestSecretCallback? secretRequestHandler;
  @override
  PasswordPromptCallback? passwordPromptHandler;
  @override
  ApprovalManager get approval => ApprovalManager();
  @override
  void setApprovalMode(ApprovalMode mode) {}
}
