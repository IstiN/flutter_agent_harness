// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2554 — chat-presentation projection UTs: every compaction-engine
/// record classifies by RECORD KIND (never by parsing marker text), so
/// the chat transcript renders system cards/controls where today it
/// renders raw user bubbles. The wire projection itself stays untouched —
/// the same messages render, only the presentation channel is new.
///
/// - UT-1 (AC1): a structured checkpoint projects ONE checkpointCard row
///   with the real owner-record shape (range + token stats + summary).
/// - UT-2 (AC2/AC3): the GOAL #2394 tail-layout fold pointer projects an
///   expandPointer row carrying the covered span's record ids.
/// - UT-3: per-record hidden markers classify as hiddenMarker rows.
/// - UT-4 (AC6): a session without compaction projects ZERO presentations
///   — every row is an ordinary row.
/// - UT-5: the classic compaction record classifies as legacySummary.
/// - UT-6: the branch-summary record classifies as branchSummary.
/// - UT-7 (AC2 legacy fixture): a pre-#2394 in-place checkpoint (layout
///   null) still classifies as checkpointCard.
/// - UT-8: `projectPathForChat` (the windowed-view arm) mirrors the
///   structured classification.

library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

AssistantMessage _assistant(String text, {List<ToolCall>? calls}) {
  return AssistantMessage(
    content: [TextContent(text: text), ...?calls],
    api: 'anthropic-messages',
    provider: 'p',
    model: 'm1',
    usage: Usage.zero,
    stopReason: StopReason.stop,
    timestamp: DateTime.utc(2026),
  );
}

ToolCall _call(String id, String name) =>
    ToolCall(id: id, name: name, arguments: {'path': 'x.dart'});

ToolResultMessage _result(String callId, String name, String text) {
  return ToolResultMessage(
    toolCallId: callId,
    toolName: name,
    content: [TextContent(text: text)],
    isError: false,
    timestamp: DateTime.utc(2026),
  );
}

void main() {
  late MemoryFileSystem fs;
  late JsonlSessionRepo repo;

  setUp(() {
    fs = MemoryFileSystem();
    repo = JsonlSessionRepo(fs: fs, sessionsRoot: '/sessions');
  });

  /// Appends the bug-fix shaped history of the projection tests:
  /// user ask, assistant call(read), result, assistant text,
  /// assistant call(bash)+result, user thanks — 7 records, file lines
  /// 2..8 (the header is line 1).
  Future<(Session, List<String>)> sessionWithHistory(Session session) async {
    final ids = <String>[];
    ids.add(await session.appendMessage(UserMessage.text('fix the login crash')));
    ids.add(await session.appendMessage(_assistant('looking', calls: [_call('c1', 'read')])));
    ids.add(await session.appendMessage(_result('c1', 'read', 'x' * 16000)));
    ids.add(await session.appendMessage(_assistant('found it — token expiry check')));
    ids.add(await session.appendMessage(_assistant('run tests', calls: [_call('c2', 'bash')])));
    ids.add(await session.appendMessage(_result('c2', 'bash', 'y' * 12000)));
    ids.add(await session.appendMessage(UserMessage.text('thanks')));
    return (session, ids);
  }

  ChatRowPresentation? presentationOfKind(
    List<ChatTranscriptRow> rows,
    ChatRowKind kind,
  ) =>
      rows
          .map((row) => row.presentation)
          .whereType<ChatRowPresentation>()
          .where((p) => p.kind == kind)
          .firstOrNull;

  test('UT-1: checkpoint row carries range, token stats and summary', () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final (_, ids) = await sessionWithHistory(session);
    await session.appendCompactCheckpoint(
      firstRecordId: ids[0],
      lastRecordId: ids[4],
      text: 'investigated login crash, found token-expiry bug',
      coversRecordIds: [ids[1], ids[2], ids[3], ids[4]],
      flattenedRecordIds: const [],
    );

    final rows = await session.buildChatTranscriptRows();

    // The wire shape is untouched: same message count as the context.
    final context = await session.buildContextMessages();
    expect(rows, hasLength(context.length));
    final cards = rows
        .map((row) => row.presentation)
        .whereType<ChatRowPresentation>()
        .where((p) => p.kind == ChatRowKind.checkpointCard)
        .toList();
    expect(cards, hasLength(1), reason: 'AC1: exactly one collapsed card');
    final card = cards.single;
    expect(card.fromSeq, 2);
    expect(card.toSeq, 6);
    expect(card.coveredTokens, greaterThan(0));
    expect(card.textTokens, greaterThan(0));
    expect(card.summary, contains('token-expiry bug'));
    expect(card.firstRecordId, ids[0]);
    expect(card.lastRecordId, ids[4]);
    // The rows whose presentation is null are the ordinary ones (the
    // swallowed bash-result marker is a hiddenMarker, not a card).
    final thanksIndex = rows.indexWhere(
      (row) =>
          row.presentation == null &&
          row.message is UserMessage &&
          (row.message as UserMessage).content == 'thanks',
    );
    expect(thanksIndex, greaterThan(0));
  });

  test('UT-2: tail-layout fold pointer row carries the covered ids', () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final (_, ids) = await sessionWithHistory(session);
    await session.appendCompactCheckpoint(
      firstRecordId: ids[0],
      lastRecordId: ids[4],
      text: 'hand-over text rides the tail',
      coversRecordIds: [ids[1], ids[2], ids[3], ids[4]],
      flattenedRecordIds: const [],
      layout: compactCheckpointLayoutTail,
    );

    final rows = await session.buildChatTranscriptRows();
    final pointer = presentationOfKind(rows, ChatRowKind.expandPointer);
    expect(pointer, isNotNull);
    expect(pointer!.fromSeq, 2);
    expect(pointer.toSeq, 6);
    // The pointer names the covered span by STABLE record ids (the
    // reveal action's payload; never positional seqs).
    expect(pointer.firstRecordId, ids[0]);
    expect(pointer.lastRecordId, ids[4]);
    // The card (the checkpoint's own text) exists separately at the tail.
    expect(presentationOfKind(rows, ChatRowKind.checkpointCard), isNotNull);
  });

  test('UT-3: hidden-range marker rows classify as hiddenMarker', () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final (_, ids) = await sessionWithHistory(session);
    await session.appendHiddenRange(recordIds: [ids[2]]);

    final rows = await session.buildChatTranscriptRows();
    final markers = rows
        .map((row) => row.presentation)
        .whereType<ChatRowPresentation>()
        .where((p) => p.kind == ChatRowKind.hiddenMarker)
        .toList();
    expect(markers, hasLength(1));
    expect(markers.single.recordIds, [ids[2]]);
    expect(markers.single.fromSeq, 4);
  });

  test('UT-4: a session without compaction has zero presentations', () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await sessionWithHistory(session);

    final rows = await session.buildChatTranscriptRows();
    expect(rows, everyElement(predicate<ChatTranscriptRow>(
      (row) => row.presentation == null,
      'has null presentation',
    )));
    // And the messages equal the wire context byte-for-byte in shape.
    final context = await session.buildContextMessages();
    expect(
      [for (final row in rows) row.message],
      hasLength(context.length),
    );
  });

  test('UT-5: classic compaction record classifies as legacySummary', () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final (_, ids) = await sessionWithHistory(session);
    await session.appendCompaction(
      summary: '## Open User Requests\n- fix the login crash\n'
          '## Hand-over\nFixed via token check.',
      firstKeptEntryId: ids[5],
      tokensBefore: 139000,
    );

    final rows = await session.buildChatTranscriptRows();
    final card = presentationOfKind(rows, ChatRowKind.legacySummary);
    expect(card, isNotNull);
    expect(card!.coveredTokens, 139000);
    expect(card.summary, contains('Open User Requests'));
  });

  test('UT-6: branch summary classifies as branchSummary', () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final (_, ids) = await sessionWithHistory(session);
    await session.moveTo(ids[2], summary: 'explored the login path on a branch');

    final rows = await session.buildChatTranscriptRows();
    expect(presentationOfKind(rows, ChatRowKind.branchSummary), isNotNull);
  });

  test('UT-7: legacy in-place checkpoint (layout null) still classifies',
      () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final (_, ids) = await sessionWithHistory(session);
    await session.appendCompactCheckpoint(
      firstRecordId: ids[0],
      lastRecordId: ids[4],
      text: 'investigated login crash',
      coversRecordIds: [ids[1], ids[2], ids[3], ids[4]],
      flattenedRecordIds: const [],
    );

    final rows = await session.buildChatTranscriptRows();
    expect(presentationOfKind(rows, ChatRowKind.checkpointCard), isNotNull);
    expect(presentationOfKind(rows, ChatRowKind.expandPointer), isNull);
  });

  test('UT-8: projectPathForChat mirrors the structured classification',
      () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final (_, ids) = await sessionWithHistory(session);
    await session.appendCompactCheckpoint(
      firstRecordId: ids[0],
      lastRecordId: ids[4],
      text: 'arc summary',
      coversRecordIds: [ids[1], ids[2], ids[3], ids[4]],
      flattenedRecordIds: const [],
    );
    final branch = await session.getBranch();

    final rows = await session.projectPathForChat(branch);
    // Structured-aware: the same shape the context projection renders
    // (cards/controls instead of the dropped-records classic arm).
    final context = await session.buildContextMessages();
    expect(rows, hasLength(context.length));
    expect(presentationOfKind(rows, ChatRowKind.checkpointCard), isNotNull);
    // Stock sessions stay byte-identical to the classic arm (AC6).
    final plain = repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final plainSession = await plain;
    await sessionWithHistory(plainSession);
    final plainRows = await plainSession.projectPathForChat(
      await plainSession.getBranch(),
    );
    final plainContext = await plainSession.buildContextMessages();
    expect(plainRows, hasLength(plainContext.length));
    expect(
      plainRows.every((row) => row.presentation == null),
      isTrue,
    );
  });

  test('UT-9: buildChatTranscriptRows and projectPathForChat carry record timestamps',
      () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    final (_, ids) = await sessionWithHistory(session);
    final branch = await session.getBranch();
    final recordTimestamps = {
      for (final record in branch) record.id: record.timestamp,
    };

    final builtRows = await session.buildChatTranscriptRows();
    expect(builtRows, isNotEmpty);
    expect(builtRows.every((row) => row.timestamp != null), isTrue);

    final projectedRows = await session.projectPathForChat(branch);
    expect(projectedRows, hasLength(builtRows.length));
    expect(projectedRows.every((row) => row.timestamp != null), isTrue);
    expect(projectedRows.first.timestamp, recordTimestamps[ids.first]);

    await session.appendCompactCheckpoint(
      firstRecordId: ids[0],
      lastRecordId: ids[4],
      text: 'arc summary',
      coversRecordIds: [ids[1], ids[2], ids[3], ids[4]],
      flattenedRecordIds: const [],
    );
    final structuredRows = await session.buildChatTranscriptRows();
    expect(
      structuredRows.where((row) => row.timestamp != null),
      isNotEmpty,
    );
    final structuredProjected = await session.projectPathForChat(
      await session.getBranch(),
    );
    expect(
      structuredProjected.where((row) => row.timestamp != null),
      isNotEmpty,
    );
  });
}
