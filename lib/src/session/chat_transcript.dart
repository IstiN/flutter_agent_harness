// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Chat-presentation projection (gh-2554): classifies projected
/// transcript messages by the RECORD KIND that produced them so a chat
/// view renders compaction-engine rows as system cards/controls instead
/// of user bubbles.
///
/// The invariant: records produced by the compaction engine (classic
/// summaries, structured checkpoints, hidden ranges, fold pointers) are
/// SYSTEM records. Classification happens HERE, at the projection, where
/// every emitted message still knows its source record — never in the
/// renderer, and never by parsing marker text. The wire/context
/// projection is untouched: the same [Message]s ride both channels, only
/// this presentation side-channel is new.
library;

import '../types.dart';

/// What a projected transcript message renders as in a chat view.
enum ChatRowKind {
  /// A structured [CompactCheckpointRecord] text — one collapsed card
  /// with range/token stats, expandable to the summary.
  checkpointCard,

  /// An engine-generated fold pointer (`[expand a-b]`, a consolidated
  /// range marker, a merged working pointer) — the control that reveals
  /// the hidden range in place.
  expandPointer,

  /// A one-record hidden marker (`[3:hidden·tool_result·4.2k]`) — a dim
  /// system line, never a user bubble.
  hiddenMarker,

  /// The classic compaction summary — a card like [ChatRowKind.checkpointCard].
  legacySummary,

  /// A branch-summary record — a card like [ChatRowKind.checkpointCard].
  branchSummary,

  /// The dropped-fold resume note (gh-1425) — a system line.
  resumeNote,
}

/// The compaction-engine facts one projected message carries to the chat
/// view. `null` presentation = an ordinary row (AC6: sessions without
/// compaction render exactly as before).
final class ChatRowPresentation {
  const ChatRowPresentation({
    required this.kind,
    this.fromSeq,
    this.toSeq,
    this.firstRecordId,
    this.lastRecordId,
    this.recordIds,
    this.coveredTokens,
    this.textTokens,
    this.summary,
  });

  /// What the row renders as.
  final ChatRowKind kind;

  /// First/last file-order alias of the covered span, when the aliasing
  /// index could resolve them. Display-only: windowed views may hold a
  /// resident window whose aliases are not absolute — the numbers are
  /// never used for addressing (actions carry record ids).
  final int? fromSeq;
  final int? toSeq;

  /// The covered span's stable record ids (checkpoints, fold pointers).
  final String? firstRecordId;
  final String? lastRecordId;

  /// The exact hidden record ids this row can reveal (hidden markers,
  /// consolidated ranges, merged pointers) — the expand action's payload.
  final List<String>? recordIds;

  /// What the covered range cost before the compaction (tokens).
  final int? coveredTokens;

  /// What the replacement text costs now (tokens).
  final int? textTokens;

  /// The card's expandable summary text (checkpoint / classic / branch).
  final String? summary;

  /// Whether [fromSeq]/[toSeq] are present, so the subtitle can show a
  /// numeric range instead of a bare count.
  bool get hasRange => fromSeq != null;
}

/// One projected transcript message plus the compaction-engine
/// presentation it renders as.
final class ChatTranscriptRow {
  const ChatTranscriptRow(this.message, {this.presentation, this.timestamp});

  /// The wire message — identical to the context projection's.
  final Message message;

  /// Null = an ordinary row (user/assistant/tool/system), rendered
  /// exactly as before this projection existed.
  final ChatRowPresentation? presentation;

  /// Timestamp of the source [SessionRecord] that produced this row, when
  /// known (null for synthetic additive rows). Used to interleave custom
  /// timeline cards (such as persisted voice calls) chronologically.
  final DateTime? timestamp;

  /// Whether this row is a compaction-engine row (never a user bubble).
  bool get isSystemRow => presentation != null;
}

/// The presentation of an engine fold pointer (tail-layout pointer,
/// consolidated range marker, merged working pointer).
ChatRowPresentation expandPointerPresentation({
  int? fromSeq,
  int? toSeq,
  String? firstRecordId,
  String? lastRecordId,
  List<String>? recordIds,
}) => ChatRowPresentation(
  kind: ChatRowKind.expandPointer,
  fromSeq: fromSeq,
  toSeq: toSeq,
  firstRecordId: firstRecordId,
  lastRecordId: lastRecordId,
  recordIds: recordIds,
);

/// The presentation of a one-record hidden marker.
ChatRowPresentation hiddenMarkerPresentation({
  required String recordId,
  int? seqIndex,
}) => ChatRowPresentation(
  kind: ChatRowKind.hiddenMarker,
  fromSeq: seqIndex,
  toSeq: seqIndex,
  recordIds: [recordId],
);
