// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2710 — `Session.projectPathMessages` UTs: the prefix-pricing twin of
/// [Session.buildTranscriptProjection]. A caller that must price an
/// EARLIER request (the resume calibration probe) needs the transcript the
/// request really carried — the fold-aware projection — never the raw
/// records: a structured fold leaves every record it does not cover
/// visible, so a raw slice after the fold under-counts the request by the
/// whole still-visible history.
///
/// - UT-1: a fold in the path renders through the projection (hidden
///   markers, checkpoint text) — NOT the raw records `projectPath` emits.
/// - UT-2: the level-0 tail blocks (the obligations/working-set scan) do
///   not ride a priced prefix.
/// - UT-3: `resetUsageEntryIds` clears those records' usage anchors, so
///   the first remaining report is the anchor the caller means to price.

library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

AssistantMessage _reported(String text, int promptTokens) => AssistantMessage(
  content: [TextContent(text: text)],
  api: 'test-api',
  provider: 'test-provider',
  model: 'test-model',
  usage: Usage(
    input: promptTokens,
    output: 10,
    cacheRead: 0,
    cacheWrite: 0,
    totalTokens: promptTokens + 10,
    cost: const UsageCost(),
  ),
  stopReason: StopReason.stop,
  timestamp: DateTime.utc(2026),
);

void main() {
  late MemoryFileSystem fs;
  late JsonlSessionRepo repo;

  setUp(() {
    fs = MemoryFileSystem();
    repo = JsonlSessionRepo(fs: fs, sessionsRoot: '/sessions');
  });

  Future<Session> seeded() async {
    final session = await repo.create(
      JsonlSessionCreateOptions(cwd: '/work', metadata: {'agent': 'cli'}),
    );
    final a = await session.appendMessage(UserMessage.text('turn a'));
    final b = await session.appendMessage(UserMessage.text('turn b'));
    final c = await session.appendMessage(UserMessage.text('turn c'));
    await session.appendHiddenRange(recordIds: [b], labels: {b: 'turn b'});
    await session.appendCompactCheckpoint(
      firstRecordId: a,
      lastRecordId: c,
      text: 'CHECKPOINT: turns a-c are folded.',
      coversRecordIds: [a, c],
      flattenedRecordIds: const [],
    );
    return session;
  }

  test('UT-1: a folded path projects through the fold, not the raw '
      'records', () async {
    final session = await seeded();
    final path = await session.getBranch();
    final priced = await session.projectPathMessages(path);
    final raw = session.projectPath(path);
    final texts = priced
        .whereType<UserMessage>()
        .map((m) => userMessageText(m.content))
        .toList();

    // The covered records render as the checkpoint's text (its marker owns
    // the position), the hidden one as a one-line marker.
    expect(
      texts.any((t) => t.contains('CHECKPOINT: turns a-c are folded.')),
      isTrue,
      reason: '$texts',
    );
    expect(
      texts.any((t) => t.startsWith('[') && t.contains('hidden')),
      isTrue,
      reason: 'the hidden record renders as a marker: $texts',
    );
    // The raw projection keeps every record's own text — the difference
    // the priced prefix must NOT have.
    final rawTexts = raw.whereType<UserMessage>().map(
      (m) => userMessageText(m.content),
    );
    expect(rawTexts, containsAll(<String>['turn a', 'turn b', 'turn c']));
    // The priced prefix carries the FOLD: the checkpoint's own text and
    // the marker, not the three records' payloads.
    expect(texts.join('\n'), contains('ckpt·'));
    expect(texts, isNot(containsAll(<String>['turn a', 'turn b', 'turn c'])));
    expect(priced.length, lessThan(raw.length));
  });

  test('UT-2: the level-0 tail blocks do not ride a priced prefix '
      '(the obligations scan is a boot-path cost)', () async {
    final session = await seeded();
    final path = await session.getBranch();
    final priced = await session.projectPathMessages(path);
    final full = (await session.buildTranscriptProjection()).messages;
    // The full projection appends the level-0 blocks on a boundary-carrying
    // path; the priced prefix stops at the transcript.
    expect(priced.length, lessThanOrEqualTo(full.length));
    expect(
      priced
          .whereType<UserMessage>()
          .map((m) => userMessageText(m.content))
          .join('\n'),
      isNot(contains('recently touched')),
    );
  });

  test('UT-3: resetUsageEntryIds clears those records\' anchors', () async {
    final session = await seeded();
    final first = await session.appendMessage(UserMessage.text('turn d'));
    final firstReply = await session.appendMessage(
      _reported('the first answer', 1000),
    );
    await session.appendMessage(UserMessage.text('turn e'));
    await session.appendMessage(_reported('the second answer', 2000));
    final path = await session.getBranch();

    // Without a reset the FIRST report is the anchor; with one, the
    // cleared record's report drops out and the second report anchors.
    final kept = await session.projectPathMessages(path);
    final firstAnchor = kept.firstWhere(
      (m) => assistantUsageOf(m) != null,
      orElse: () => fail('no anchor without a reset'),
    );
    expect(
      (firstAnchor as AssistantMessage).usage.input,
      1000,
      reason: 'without a reset the FIRST report anchors',
    );

    final afterFirst = await session.projectPathMessages(
      path,
      resetUsageEntryIds: {first, firstReply},
    );
    final anchors = [
      for (final message in afterFirst)
        if (assistantUsageOf(message) != null) message,
    ];
    expect(anchors, hasLength(1), reason: 'only the second report anchors');
    expect(
      (anchors.single as AssistantMessage).usage.input,
      2000,
      reason: 'the first report lost its anchor',
    );
  });

  test('UT-4: a mid-chain window whose newest fold is STRUCTURED vouches '
      'for no anchor (gh-2710, the same fold-is-not-a-boundary rule)', () async {
    final session = await repo.create(
      JsonlSessionCreateOptions(cwd: '/work', metadata: {'agent': 'cli'}),
    );
    for (var i = 0; i < 300; i++) {
      await session.appendMessage(UserMessage.text('filler $i'));
    }
    final fold = await session.appendMessage(UserMessage.text('fold a'));
    await session.appendCompactCheckpoint(
      firstRecordId: fold,
      lastRecordId: fold,
      text: 'CHECKPOINT: the filler is folded.',
      coversRecordIds: [fold],
      flattenedRecordIds: const [],
    );
    for (var i = 0; i < 8; i++) {
      await session.appendMessage(UserMessage.text('later $i'));
    }
    await session.appendMessage(UserMessage.text('turn'));
    await session.appendMessage(_reported('the answer', 4000));

    final meta = await session.getMetadata();
    final windowed = await repo.open(meta, windowed: true);
    final branch = await windowed.getBranch();
    expect(
      branch.first.parentId,
      isNotNull,
      reason: 'the residency window cut the head — a mid-chain path',
    );
    // The checkpoint and the report are resident, the head is NOT: the
    // report's request carried the whole visible history above the fold,
    // so pricing it against this projection reads the ratio high. The
    // projection must not hand that anchor to the engine
    // (`AgentState.messages =` derives the overhead calibration from it).
    final projected = (await windowed.buildTranscriptProjection()).messages;
    final anchors = [
      for (final message in projected)
        if (assistantUsageOf(message) != null) message,
    ];
    expect(
      anchors,
      isEmpty,
      reason:
          'a structured fold above a mid-chain edge cannot vouch for an '
          'anchor: ${anchors.map((m) => assistantUsageOf(m)?.input).toList()}',
    );
  });
}
