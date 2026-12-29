// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2554 — the transcript's compaction-row mapping: SDK presentation
/// rows ([ChatTranscriptRow]) → the chat's [FaChatMessage]s.
///
/// The classification invariant lives at the projection: this mapper only
/// translates record-kind facts into roles — compaction-engine rows
/// render as system cards / expand controls / dim system lines, NEVER as
/// user bubbles; ordinary rows go through the shared message projection
/// unchanged.
library;

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// The wire text of a projected message (markers and summaries are
/// user-role text on the context; tool-result pair keepers stay tool
/// results). Used for the card/control rows' content so copy/markdown
/// parity holds.
String _messageText(Message message) => switch (message) {
  UserMessage(:final content) when content is String => content,
  UserMessage(:final content) => [
    for (final block in content as List<ContentBlock>)
      if (block is TextContent) block.text,
  ].join('\n'),
  ToolResultMessage(:final content) => [
    for (final block in content)
      if (block is TextContent) block.text,
  ].join('\n'),
  _ => '',
};

/// Maps the projected transcript rows to chat messages.
///
/// [ordinaryRow] is the host's existing message projection (the shared
/// `_toChatMessage`) — every presentation-null row passes through it
/// untouched, so stock sessions render byte-identically (AC6).
List<FaChatMessage> chatRowsToFaChatMessages(
  List<ChatTranscriptRow> rows, {
  required FaChatMessage Function(Message message) ordinaryRow,
}) => [for (final row in rows) _rowToChatMessage(row, ordinaryRow)];

FaChatMessage _rowToChatMessage(
  ChatTranscriptRow row,
  FaChatMessage Function(Message message) ordinaryRow,
) {
  final built = _buildRowMessage(row, ordinaryRow);
  built.timestamp ??= row.timestamp;
  return built;
}

FaChatMessage _buildRowMessage(
  ChatTranscriptRow row,
  FaChatMessage Function(Message message) ordinaryRow,
) {
  final presentation = row.presentation;
  if (presentation == null) return ordinaryRow(row.message);
  switch (presentation.kind) {
    case ChatRowKind.checkpointCard:
    case ChatRowKind.legacySummary:
    case ChatRowKind.branchSummary:
      return FaChatMessage(
        role: 'compaction',
        content: _messageText(row.message),
        data: FaChatCompactionCard(
          fromSeq: presentation.fromSeq,
          toSeq: presentation.toSeq,
          coveredTokens: presentation.coveredTokens,
          textTokens: presentation.textTokens,
          firstRecordId: presentation.firstRecordId,
          lastRecordId: presentation.lastRecordId,
          summary: presentation.summary ?? _messageText(row.message),
        ),
      );
    case ChatRowKind.expandPointer:
      return FaChatMessage(
        role: 'compactionExpand',
        content: _messageText(row.message),
        data: FaChatExpandControl(
          fromSeq: presentation.fromSeq,
          toSeq: presentation.toSeq,
          firstRecordId: presentation.firstRecordId,
          lastRecordId: presentation.lastRecordId,
          recordIds: presentation.recordIds,
        ),
      );
    case ChatRowKind.hiddenMarker:
      // The tool-result pair keeper keeps its tool row (same styling as
      // today); every other marker becomes a dim system line — never a
      // user bubble (AC2).
      if (row.message is ToolResultMessage) return ordinaryRow(row.message);
      return FaChatMessage(role: 'system', content: _messageText(row.message));
    case ChatRowKind.resumeNote:
      return FaChatMessage(role: 'system', content: _messageText(row.message));
  }
}
