// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2554 — the app-side chat-row mapper: SDK presentation rows →
/// transcript messages. Compaction-engine rows become the system roles
/// (`compaction` card / `compactionExpand` control / dim system lines);
/// ordinary rows pass through the shared `_toChatMessage` projection
/// untouched (AC6).
library;

import 'package:fa/services/chat_compaction_rows.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

UserMessage _user(String text) => UserMessage.text(text);

ToolResultMessage _tool(String callId, String name, String text) =>
    ToolResultMessage(
      toolCallId: callId,
      toolName: name,
      content: [TextContent(text: text)],
      isError: false,
      timestamp: DateTime.utc(2026),
    );

void main() {
  ChatTranscriptRow row(Message message, [ChatRowPresentation? presentation]) =>
      ChatTranscriptRow(message, presentation: presentation);

  test('ordinary rows pass through untouched (AC6)', () {
    final rows = [row(_user('hello')), row(_user('fix the login crash'))];
    final messages = chatRowsToFaChatMessages(
      rows,
      ordinaryRow: (message) => FaChatMessage(role: 'user', content: 'as-is'),
    );
    expect(messages, hasLength(2));
    expect(messages.every((m) => m.role == 'user'), isTrue);
  });

  test('a checkpoint row becomes ONE compaction card with structured data', () {
    final rows = [
      row(
        _user('[2-141:ckpt·139k→864tok·covers:2,7-8,…]\nsummary text'),
        const ChatRowPresentation(
          kind: ChatRowKind.checkpointCard,
          fromSeq: 2,
          toSeq: 141,
          coveredTokens: 139000,
          textTokens: 864,
          firstRecordId: 'r2',
          lastRecordId: 'r141',
          recordIds: ['r7'],
          summary: 'summary text',
        ),
      ),
    ];
    final messages = chatRowsToFaChatMessages(
      rows,
      ordinaryRow: (message) => FaChatMessage(role: 'user', content: 'X'),
    );
    expect(messages, hasLength(1));
    final card = messages.single;
    expect(card.role, 'compaction');
    expect(card.data, isA<FaChatCompactionCard>());
    final data = card.data as FaChatCompactionCard;
    expect(data.fromSeq, 2);
    expect(data.toSeq, 141);
    expect(data.coveredTokens, 139000);
    expect(data.textTokens, 864);
    expect(data.summary, 'summary text');
    // The content keeps the wire text (copy/markdown parity).
    expect(card.content, contains('ckpt·'));
  });

  test('a fold-pointer row becomes the expand control', () {
    final rows = [
      row(
        _user('[expand 3-140]'),
        const ChatRowPresentation(
          kind: ChatRowKind.expandPointer,
          fromSeq: 3,
          toSeq: 140,
          firstRecordId: 'r3',
          lastRecordId: 'r140',
        ),
      ),
    ];
    final messages = chatRowsToFaChatMessages(
      rows,
      ordinaryRow: (message) => FaChatMessage(role: 'user', content: 'X'),
    );
    expect(messages.single.role, 'compactionExpand');
    final control = messages.single.data as FaChatExpandControl;
    expect(control.fromSeq, 3);
    expect(control.toSeq, 140);
    expect(control.firstRecordId, 'r3');
    expect(control.hasPayload, isTrue);
  });

  test('hidden markers: tool-result pair keepers stay tool rows, the rest '
      'become dim system lines — never user bubbles (AC2)', () {
    final rows = [
      row(
        _tool('c1', 'read', '[4:hidden·tool_result·4.2k·"first line…"]'),
        const ChatRowPresentation(
          kind: ChatRowKind.hiddenMarker,
          fromSeq: 4,
          toSeq: 4,
          recordIds: ['r4'],
        ),
      ),
      row(
        _user('[6:hidden·assistant·1.1k·"looking"]'),
        const ChatRowPresentation(
          kind: ChatRowKind.hiddenMarker,
          fromSeq: 6,
          toSeq: 6,
          recordIds: ['r6'],
        ),
      ),
    ];
    final messages = chatRowsToFaChatMessages(
      rows,
      ordinaryRow: (message) => switch (message) {
        ToolResultMessage() => FaChatMessage(role: 'tool', content: 'T'),
        _ => FaChatMessage(role: 'user', content: 'U'),
      },
    );
    expect(messages[0].role, 'tool', reason: 'pair keeper keeps its row');
    expect(messages[1].role, 'system', reason: 'never a user bubble');
  });

  test('legacy classic summary and branch summary rows become cards', () {
    final rows = [
      row(
        _user('<summary>\nhand-over\n</summary>'),
        const ChatRowPresentation(
          kind: ChatRowKind.legacySummary,
          coveredTokens: 139000,
          summary: 'hand-over',
        ),
      ),
      row(
        _user('branch summary text'),
        const ChatRowPresentation(
          kind: ChatRowKind.branchSummary,
          summary: 'branch summary text',
        ),
      ),
    ];
    final messages = chatRowsToFaChatMessages(
      rows,
      ordinaryRow: (message) => FaChatMessage(role: 'user', content: 'X'),
    );
    expect(messages[0].role, 'compaction');
    expect((messages[0].data as FaChatCompactionCard).coveredTokens, 139000);
    expect(messages[1].role, 'compaction');
    expect(messages.every((m) => m.role != 'user'), isTrue);
  });

  test('the dropped-fold resume note becomes a system line', () {
    final rows = [
      row(
        _user('[resume] structured fold #3 (hidden_range) dropped'),
        const ChatRowPresentation(kind: ChatRowKind.resumeNote),
      ),
    ];
    final messages = chatRowsToFaChatMessages(
      rows,
      ordinaryRow: (message) => FaChatMessage(role: 'user', content: 'X'),
    );
    expect(messages.single.role, 'system');
  });

  test('card/control/system rows project block-content user messages, '
      'tool results and assistant text to their wire text (copy parity)', () {
    // _messageText's non-plain-string arms: a multi-part user record
    // (text + image + text), a tool-result record (text + image), and a
    // non-user/tool message (assistant) projecting to '' — the revealed
    // history can contain all three shapes (gh-2554 AC3).
    final rows = [
      row(
        UserMessage(
          content: const [
            TextContent(text: 'part one'),
            ImageContent(data: 'aGk=', mimeType: 'image/png'),
            TextContent(text: 'part two'),
          ],
          timestamp: DateTime.utc(2026),
        ),
        const ChatRowPresentation(
          kind: ChatRowKind.checkpointCard,
          coveredTokens: 100,
          summary: 's',
        ),
      ),
      row(
        ToolResultMessage(
          toolCallId: 'c9',
          toolName: 'read',
          content: [
            TextContent(text: 'res text'),
            ImageContent(data: 'aGk=', mimeType: 'image/png'),
          ],
          isError: false,
          timestamp: DateTime.utc(2026),
        ),
        const ChatRowPresentation(
          kind: ChatRowKind.expandPointer,
          fromSeq: 1,
          toSeq: 2,
          firstRecordId: 'r1',
          lastRecordId: 'r2',
        ),
      ),
      row(
        AssistantMessage(
          content: [TextContent(text: 'thinking out loud')],
          api: 'anthropic-messages',
          provider: 'p',
          model: 'm1',
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: DateTime.utc(2026),
        ),
        const ChatRowPresentation(kind: ChatRowKind.resumeNote),
      ),
    ];
    final messages = chatRowsToFaChatMessages(
      rows,
      ordinaryRow: (message) => FaChatMessage(role: 'user', content: 'X'),
    );
    expect(messages[0].content, 'part one\npart two');
    expect(messages[1].content, 'res text');
    expect(messages[2].content, '', reason: 'assistant text is not wire text');
  });
}
