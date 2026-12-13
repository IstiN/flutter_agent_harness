// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2759 — one post-fold basis: a durable windowed-compaction
/// checkpoint is the single live-and-resumed context basis.
///
/// The incident (single writer, mandatory): a live session over a
/// windowed storage slides its window up ([WindowedSessionStorage.
/// loadOlder] evicts the newest side); every append through the
/// `Session` then lands below the window (`_appendedBelow`) — reachable
/// through `getBranch` but ABSENT from `getEntries`. The standalone
/// checkpoint pass then:
///   1. summarizes and durably persists those covered records but
///      counts the receipt through a `getEntries`-based `RecordSeqIndex`
///      → `summarizedCount == 0` → the CLI logs `no-op`;
///   2. keeps the fresh pre-fold usage anchor (the per-open exemption in
///      `_staleUsageAnchorEntryIds`) → the post-fold basis stays flat;
///   3. gates the next pass on that flat basis → spurious second/third
///      summarizer calls while the CLI pre-flight holds input busy.
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/compaction/structured/engine.dart';
import 'package:test/test.dart';

AssistantMessage _assistant(
  String text, {
  int anchorTokens = 0,
  List<ToolCall>? calls,
}) => AssistantMessage(
  content: [
    TextContent(text: text),
    ...?calls,
  ],
  api: 'anthropic-messages',
  provider: 'p',
  model: 'm1',
  usage: anchorTokens == 0
      ? Usage.zero
      : Usage(
          input: anchorTokens,
          output: 0,
          cacheRead: 0,
          cacheWrite: 0,
          totalTokens: anchorTokens,
          cost: const UsageCost(),
        ),
  stopReason: StopReason.stop,
  timestamp: DateTime.utc(2026),
);

ToolResultMessage _result(String callId, String name, String text) =>
    ToolResultMessage(
      toolCallId: callId,
      toolName: name,
      content: [TextContent(text: text)],
      isError: false,
      timestamp: DateTime.utc(2026),
    );

/// Window 800, reserve 200 -> trigger 600; keep-recent 200.
const _settings = CompactionSettings(
  enabled: true,
  reserveTokens: 200,
  keepRecentTokens: 200,
);

final Model _model = const Model(
  id: 'm1',
  api: 'anthropic-messages',
  provider: 'p',
  baseUrl: 'http://localhost:1',
  contextWindow: 800,
  maxTokens: 4096,
);

final class _HooksProbe implements StructuredCompactorHooks {
  final passes = <StructuredCompactionPass>[];
  @override
  void onDelta(String delta) {}
  @override
  void onPass(StructuredCompactionPass pass) => passes.add(pass);
}

void main() {
  late MemoryFileSystem fs;
  setUp(() {
    fs = MemoryFileSystem();
  });

  /// The incident shape, single writer: a linear history is written to
  /// the file, a windowed storage opens at the tail with tiny caps, the
  /// scrollback slides the newest side out, and the live turn appends
  /// THROUGH the session — those appends land in `_appendedBelow`
  /// (branch-visible, `getEntries`-invisible). The fresh pre-fold usage
  /// anchor rides the newest assistant.
  Future<(Session, AgentState, _HooksProbe, int Function())>
  incidentSession() async {
    final session = await JsonlSessionRepo(
      fs: fs,
      sessionsRoot: '/sessions',
    ).create(JsonlSessionCreateOptions(cwd: '/work'));
    // Deep history: filler the tiny window will not keep resident.
    for (var i = 0; i < 24; i++) {
      await session.appendMessage(UserMessage.text('old question $i'));
      await session.appendMessage(_assistant('old answer $i'));
    }
    final path = (await session.getMetadata()).path;
    // Reopen windowed at the tail (the CLI resume). The full storage
    // above is quiescent — this leg has a single live writer.
    final storage = await WindowedSessionStorage.open(
      fs,
      path,
      chunkRecords: 4,
      residentRecords: 8,
    );
    // Scrollback: the newest side slides out; the true leaf rides up.
    await storage.loadOlder();
    final live = Session(storage);
    // The live turn, appended through the windowed session — every
    // record below lands in `_appendedBelow` and joins `_appendedSinceOpen`.
    await live.appendMessage(UserMessage.text('start the run'));
    await live.appendMessage(
      _assistant(
        'reading',
        calls: [ToolCall(id: 'c0', name: 'grep', arguments: const {})],
      ),
    );
    await live.appendMessage(_result('c0', 'grep', 'm' * 1200));
    await live.appendMessage(UserMessage.text('and the linter'));
    await live.appendMessage(
      _assistant(
        'linting',
        calls: [ToolCall(id: 'c1', name: 'read', arguments: const {})],
      ),
    );
    await live.appendMessage(_result('c1', 'read', 'x' * 800));
    await live.appendMessage(
      _assistant(
        'typing',
        calls: [ToolCall(id: 'c2', name: 'bash', arguments: const {})],
      ),
    );
    await live.appendMessage(_result('c2', 'bash', 'y' * 800));
    // The fresh pre-fold anchor: prices the whole pre-fold request.
    await live.appendMessage(_assistant('mid analysis', anchorTokens: 700));
    await live.appendMessage(_assistant('wrapping up'));
    await live.appendMessage(UserMessage.text('now the report please'));

    final state = AgentState(
      model: _model,
      messages: await live.buildContextMessages(),
    );
    int basis() => estimateRequestTokens(state.messages);
    final probe = _HooksProbe();
    return (live, state, probe, basis);
  }

  group('REG-02 — incident-shaped post-fold basis (single writer)', () {
    test('the durable checkpoint counts its covered records, resets the '
        'pre-fold anchor, and finishes without a second summarizer', () async {
      final (session, state, probe, basis) = await incidentSession();
      final before = basis();
      expect(
        before,
        greaterThan(600),
        reason:
            'fixture check: the fresh '
            'anchor prices the gate basis over the trigger',
      );

      var summarizerCalls = 0;
      final compactor = StructuredCompactor(
        session: session,
        state: state,
        window: 800,
        settings: _settings,
        judge: (ledger, [token]) async => '[]',
        summarize: (request) async {
          summarizerCalls++;
          return SummarizationResult.success(
            'checkpoint: covered records folded (gh-2759 fixture)',
          );
        },
        checkpointPrompt: 'CHECKPOINT INSTRUCTIONS',
        hooks: probe,
      );
      final settled = await compactor.run();
      expect(settled, isTrue);

      // -- 1. A durable checkpoint was written.
      final branch = await session.getBranch();
      final checkpoints = branch.whereType<CompactCheckpointRecord>().toList();
      expect(checkpoints, isNotEmpty, reason: 'the pass must persist');
      final covered = checkpoints.first.coversRecordIds;

      // -- AC1/PF1: the receipt counts every real covered record once —
      // including the below-window (`_appendedBelow`) ones.
      var coveredResolvable = 0;
      for (final id in covered) {
        if (await session.getEntry(id) != null) coveredResolvable++;
      }
      final checkpointPasses = probe.passes
          .where((p) => p.kind == 'checkpoint' && p.ok)
          .toList();
      expect(checkpointPasses, isNotEmpty);
      expect(
        covered,
        hasLength(greaterThanOrEqualTo(5)),
        reason: 'fixture check: the fold covers the deep records',
      );
      expect(
        checkpointPasses.first.summarizedCount,
        coveredResolvable,
        reason:
            'AC1: summarizedCount counts the real covered records '
            '(not the getEntries-resident subset)',
      );

      // -- AC3/PF3: the pre-fold fresh anchor cannot survive the new
      // boundary — the post-fold basis is strictly lower.
      final first = checkpointPasses.first;
      expect(
        first.tokensAfter,
        lessThan(first.tokensBefore),
        reason: 'AC3: the post-fold basis shrinks with the projection',
      );

      // -- AC5/PF4: the stale basis cannot summon a second pass.
      expect(
        summarizerCalls,
        1,
        reason:
            'AC5: zero spurious summarizer calls after the durable '
            'checkpoint',
      );
      expect(probe.passes.where((p) => p.kind == 'checkpoint'), hasLength(1));

      // -- AC6 seed: the gate settles below the trigger — the CLI
      // pre-flight would release.
      expect(basis(), lessThanOrEqualTo(600));
    });

    test('IT-04 seed — live continuation and kill/reopen select the same '
        'messages and token basis at the checkpoint', () async {
      final (session, state, probe, basis) = await incidentSession();
      final compactor = StructuredCompactor(
        session: session,
        state: state,
        window: 800,
        settings: _settings,
        judge: (ledger, [token]) async => '[]',
        summarize: (request) async =>
            SummarizationResult.success('checkpoint: folded'),
        checkpointPrompt: 'CHECKPOINT INSTRUCTIONS',
        hooks: probe,
      );
      expect(await compactor.run(), isTrue);
      final liveMessages = await session.buildContextMessages();
      final liveBasis = basis();
      final liveBranch = await session.getBranch();
      final liveCkpt = liveBranch
          .whereType<CompactCheckpointRecord>()
          .map((r) => r.id)
          .toList();

      // Kill/reopen: a fresh windowed open with the CLI's measured
      // budget walk (`ensureCompactionBoundaryResident`).
      final reopened = Session(
        await WindowedSessionStorage.open(
          fs,
          (await session.getMetadata()).path,
          chunkRecords: 4,
          residentRecords: 8,
        ),
      );
      expect(
        await reopened.ensureCompactionBoundaryResident(tokenBudget: 600),
        isTrue,
      );
      final reopenedMessages = await reopened.buildContextMessages();

      // The same newest checkpoint is the basis on both sides.
      final reopenedCkpt = (await reopened.getBranch())
          .whereType<CompactCheckpointRecord>()
          .map((r) => r.id)
          .toList();
      expect(
        reopenedCkpt,
        liveCkpt,
        reason:
            'AC7: the same checkpoint '
            'serves live continuation and the reopened projection',
      );

      // AC7: identical selected messages AT the checkpoint — the kept
      // tail from the newest checkpoint marker onward is the same
      // ordered projection (records the checkpoint covered render as
      // its marker on both sides). Marker lines carry residency-
      // dependent numeric aliases, so texts compare digit-normalized.
      // (History the residency window cut above the fold is the
      // windowed-resume domain, gh-2710 — not this basis contract.)
      String norm(Message m) => (switch (m) {
        UserMessage() => m.content is String ? m.content as String : '',
        AssistantMessage() => [
          for (final c in m.content)
            if (c is TextContent) c.text,
        ].join('\n'),
        ToolResultMessage() => [
          for (final c in m.content)
            if (c is TextContent) c.text,
        ].join('\n'),
        _ => '',
      }).replaceAll(RegExp(r'\d+'), '#');
      List<String> suffixAtCheckpoint(List<Message> messages) {
        var start = 0;
        for (var i = 0; i < messages.length; i++) {
          final m = messages[i];
          if (m is UserMessage &&
              m.content is String &&
              (m.content as String).contains('checkpoint: folded')) {
            start = i;
          }
        }
        return [for (final m in messages.skip(start)) '${m.role}:${norm(m)}'];
      }

      expect(
        suffixAtCheckpoint(reopenedMessages),
        suffixAtCheckpoint(liveMessages),
        reason: 'AC7: identical ordered kept tail at the same checkpoint',
      );

      // The same token basis: both re-derived from the post-fold
      // projection — the stale pre-fold anchor prices neither.
      final reopenedBasis = estimateRequestTokens(reopenedMessages);
      expect(reopenedBasis, lessThanOrEqualTo(600));
      expect(liveBasis, lessThanOrEqualTo(600));
      expect(
        reopenedBasis,
        lessThan(700),
        reason: 'the 700-token pre-fold anchor prices nothing',
      );
    });

    test(
      'IT-03 seed — a valid post-boundary basis genuinely over the '
      'trigger still gets its necessary pass (no blanket one-pass cap)',
      () async {
        final repo = JsonlSessionRepo(fs: fs, sessionsRoot: '/sessions');
        final session = await repo.create(
          JsonlSessionCreateOptions(cwd: '/work'),
        );
        await session.appendMessage(UserMessage.text('fix the crash'));
        await session.appendMessage(
          _assistant(
            'looking',
            calls: [ToolCall(id: 'c1', name: 'read', arguments: const {})],
          ),
        );
        await session.appendMessage(_result('c1', 'read', 'x' * 4000));
        await session.appendMessage(_assistant('root cause found'));
        final state = AgentState(
          model: _model,
          messages: await session.buildContextMessages(),
        );
        var summarizerCalls = 0;
        StructuredCompactor buildCompactor() => StructuredCompactor(
          session: session,
          state: state,
          window: 800,
          settings: _settings,
          judge: (ledger, [token]) async => '[]',
          summarize: (request) async {
            summarizerCalls++;
            return SummarizationResult.success('checkpoint: folded');
          },
          checkpointPrompt: 'CHECKPOINT INSTRUCTIONS',
        );

        // Run 1 folds the pressure and settles below the trigger.
        expect(await buildCompactor().run(), isTrue);
        final settled = estimateRequestTokens(state.messages);
        expect(settled, lessThanOrEqualTo(600));
        final callsAfterRun1 = summarizerCalls;
        expect(callsAfterRun1, greaterThanOrEqualTo(1));

        // A genuine post-boundary anchor: its request was built from the
        // post-fold projection, so it is vouchable (AC4) — and it is
        // over the trigger again.
        await session.appendMessage(
          _assistant('the next marathon turn', anchorTokens: 700),
        );
        state.messages = await session.buildContextMessages();
        expect(estimateRequestTokens(state.messages), greaterThan(600));

        // Run 2 must DO the necessary work — the gate must not read the
        // fresh post-boundary basis as invalidated state (E6).
        expect(await buildCompactor().run(), isTrue);
        expect(
          summarizerCalls,
          greaterThan(callsAfterRun1),
          reason:
              'E6/AC5: real remaining pressure over the valid '
              'post-fold basis still summons necessary work',
        );
        expect(
          estimateRequestTokens(state.messages),
          lessThanOrEqualTo(600),
          reason: 'the necessary pass settles the pressure',
        );
      },
    );
  });
}
