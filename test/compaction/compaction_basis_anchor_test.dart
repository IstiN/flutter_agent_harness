// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2237 — the compaction basis contract: usage anchors travel with the
/// data through `refreshAgentState`, so the arming gate's basis and the
/// structured engine's own basis are ONE measurement of ONE message list.
/// The field defect: the gate armed on a usage-anchored over-trigger
/// basis, the engine's state refresh blanket-zeroed every anchor, the
/// re-derived chars/4 basis sat under the trigger, and the run exited
/// with zero passes and zero receipts — over and over (six
/// `auto-compact start` receipts, tokens growing).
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

/// Window 800, reserve 200 -> trigger 600.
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

void main() {
  late MemoryFileSystem fs;
  late JsonlSessionRepo repo;

  setUp(() {
    fs = MemoryFileSystem();
    repo = JsonlSessionRepo(fs: fs, sessionsRoot: '/sessions');
  });

  /// A session whose LAST assistant carries a provider usage anchor of
  /// [anchorTokens] tokens while the raw bytes price only a fraction of
  /// it — the exact shape where an unanchored re-derivation collapses
  /// the basis under the trigger (PF1/PF4).
  Future<(Session, AgentState)> anchoredSession({
    int anchorTokens = 700,
  }) async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await session.appendMessage(UserMessage.text('fix the login crash'));
    await session.appendMessage(
      _assistant(
        'looking',
        calls: [ToolCall(id: 'c1', name: 'read', arguments: const {})],
      ),
    );
    await session.appendMessage(_result('c1', 'read', 'x' * 400));
    await session.appendMessage(
      _assistant('root cause found', anchorTokens: anchorTokens),
    );
    final state = AgentState(
      model: _model,
      messages: await session.buildContextMessages(),
    );
    return (session, state);
  }

  group('UT-1 — refreshAgentState preserves projection-curated anchors', () {
    test(
      'an anchor on a current (non-stale) assistant survives the refresh',
      () async {
        final (session, state) = await anchoredSession();
        // Sanity: the live basis the gate measures is anchored — the raw
        // bytes alone sit well under the 700-token anchor.
        expect(estimateContextTokens(state.messages).tokens, 700);

        await refreshAgentState(session, state);

        final assistants = state.messages
            .whereType<AssistantMessage>()
            .toList();
        expect(
          assistants.last.usage.totalTokens,
          700,
          reason:
              'gh-2237: the state rebuild must not blanket-zero the '
              'anchor the projection curated',
        );
        expect(estimateContextTokens(state.messages).tokens, 700);
      },
    );
  });

  group('UT-2 — boundary-keyed stale anchors stay reset (gh-2097 twin)', () {
    test('anchors behind a compaction boundary do not resurrect the '
        'pre-fold size through the refresh', () async {
      final session = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work'),
      );
      await session.appendMessage(UserMessage.text('old'));
      final kept = await session.appendMessage(
        _assistant('kept carrier', anchorTokens: 201798),
      );
      await session.appendCompaction(
        summary: 'earlier marathon digest',
        firstKeptEntryId: kept,
        tokensBefore: 201798,
      );
      await session.appendMessage(_assistant('fresh turn', anchorTokens: 50));

      final state = AgentState(
        model: _model,
        messages: await session.buildContextMessages(),
      );
      await refreshAgentState(session, state);

      // The stale pre-boundary anchor must stay RESET: the projection's
      // boundary-keyed normalization is the single anchor authority, and
      // the refresh must not re-arm the pre-fold 201k size.
      final messages = state.messages;
      expect(estimateContextTokens(messages).tokens, lessThan(1000));
      final texts = [
        for (final m in messages)
          if (m is AssistantMessage)
            m.content.whereType<TextContent>().map((b) => b.text).join(),
      ];
      expect(texts, contains('kept carrier'));
    });
  });

  group('UT-3 — the gate basis and the engine basis are one measurement', () {
    test(
      'the refreshed engine basis equals the gate basis, both orders',
      () async {
        final (session, state) = await anchoredSession();
        int basis(List<Message> messages) => estimateRequestTokens(
          messages,
          systemPrompt: state.systemPrompt,
          tools: state.tools,
        );

        // Gate order: measure first, refresh second (the funnel's order —
        // agent_cli_compaction.dart measures, THEN the engine refreshes).
        final gateFirst = basis(state.messages);
        await refreshAgentState(session, state);
        final engineBasis = basis(state.messages);

        expect(
          gateFirst,
          700,
          reason: 'the gate measures the usage-anchored basis',
        );
        expect(
          engineBasis,
          gateFirst,
          reason:
              'gh-2237: two derivations of one transcript must never '
              'diverge — the engine must not re-derive a different basis',
        );

        // Reverse order: refresh first, measure second (a pre-flight
        // compaction runs the refresh before anything measures).
        await refreshAgentState(session, state);
        expect(basis(state.messages), gateFirst);
      },
    );

    test(
      'no anchors from turn one: both derivations agree trivially (E2)',
      () async {
        final session = await repo.create(
          JsonlSessionCreateOptions(cwd: '/work'),
        );
        await session.appendMessage(UserMessage.text('plain'));
        await session.appendMessage(_assistant('plain answer'));
        final state = AgentState(
          model: _model,
          messages: await session.buildContextMessages(),
        );
        int basis(List<Message> messages) => estimateRequestTokens(
          messages,
          systemPrompt: state.systemPrompt,
          tools: state.tools,
        );
        final gateFirst = basis(state.messages);
        await refreshAgentState(session, state);
        expect(basis(state.messages), gateFirst);
      },
    );
  });

  group('AC6/IT-5 — an anchored over-trigger UNFORCED run still folds', () {
    test('the gate-armed basis reaches the judge (no silent under-trigger '
        'exit)', () async {
      final (session, state) = await anchoredSession();
      // The gate's basis is over the 600 trigger — this is what arms the
      // post-run funnel in the field incident.
      expect(estimateRequestTokens(state.messages), greaterThan(600));

      var judgeCalls = 0;
      final passes = <StructuredCompactionPass>[];
      final compactor = StructuredCompactor(
        session: session,
        state: state,
        window: 800,
        settings: _settings,
        protectLastN: 0,
        maxHidePasses: 1,
        judge: (ledger, [token]) async {
          judgeCalls++;
          // Hide the read pair: the assistant carrier snaps the whole
          // group with its result.
          return '["3"]';
        },
        summarize: (request) async =>
            SummarizationResult.success('digest of the login-crash fix'),
        checkpointPrompt: 'DIGEST INSTRUCTIONS',
        hooks: StructuredCompactorHooksProbe(passes),
      );

      final underPressure = await compactor.run();

      expect(
        judgeCalls,
        greaterThanOrEqualTo(1),
        reason:
            'pre-fix the collapsed chars/4 basis exited under-trigger '
            'before the judge ever ran',
      );
      expect(
        passes,
        isNotEmpty,
        reason: 'the fold must perform at least one visible pass',
      );
      expect(underPressure, isTrue);
    });
  });

  group('UT-5 — boundary-less windowed resume tails cannot vouch load-time '
      'anchors (review: the AC1 counterexample)', () {
    /// A boundary-less session whose persisted tail carries a
    /// generation-time anchor reporting the PRE-TRIM size: 800 filler
    /// records sit above a windowed resume's residency window (the
    /// maxPages-exhausted walk), the anchored tail below it. No
    /// boundary record anywhere — UT-2's twin needs one, E2 needs no
    /// anchors; this is exactly the gap between them.
    Future<(Session, Session)> resumedTailSession() async {
      final session = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work'),
      );
      for (var i = 0; i < 800; i++) {
        await session.appendMessage(UserMessage.text('m$i'));
      }
      await session.appendMessage(UserMessage.text('fix the login crash'));
      await session.appendMessage(
        _assistant(
          'looking',
          calls: [ToolCall(id: 'c1', name: 'read', arguments: const {})],
        ),
      );
      await session.appendMessage(_result('c1', 'read', 'x' * 400));
      await session.appendMessage(
        _assistant('root cause found', anchorTokens: 201798),
      );
      final meta = await session.getMetadata();
      final resumed = await repo.open(meta, windowed: true);
      return (session, resumed);
    }

    test(
      'gate basis vs engine basis after a maxPages-exhausted resume, '
      'no boundary records: the refresh must not re-arm the phantom',
      () async {
        final (_, resumed) = await resumedTailSession();

        // The field sequence: the boundary walk exhausts maxPages —
        // the resident tail is a valid budget-truncated resume and the
        // boot cap owns the residue.
        expect(
          await resumed.ensureCompactionBoundaryResident(maxPages: 1),
          isFalse,
          reason: 'fixture check: maxPages exhaustion',
        );
        final branch = await resumed.getBranch();
        expect(
          branch.whereType<CompactionRecord>(),
          isEmpty,
          reason: 'fixture check: no boundary record in the resident tail',
        );
        expect(
          branch.first.parentId,
          isNotNull,
          reason:
              'fixture check: the walk stopped mid-chain — the head '
              'is non-resident, the tail cannot vouch its anchors',
        );

        // The CLI resume (session_commands.dart): build from the
        // projection, then zero loaded anchors — the gate measures
        // chars/4 over the REAL resident tail.
        final state = AgentState(
          model: _model,
          messages: resetLoadedUsageAnchors(
            await resumed.buildContextMessages(),
          ),
        );
        int basis(List<Message> messages) => estimateRequestTokens(
          messages,
          systemPrompt: state.systemPrompt,
          tools: state.tools,
        );
        final gateBasis = basis(state.messages);

        // The engine refresh (refreshAgentState): the projection is the
        // anchor authority — and a head-truncated boundary-less tail
        // cannot vouch the persisted generation-time anchor. Re-arming
        // it prices the request at the pre-trim 201798 (183k on a 27k
        // branch, the gh-2237 divergence class in reverse: the engine
        // folds far past the real over-amount).
        await refreshAgentState(resumed, state);

        expect(
          basis(state.messages),
          gateBasis,
          reason:
              'gh-2237 AC1: the engine basis is the gate basis after a '
              'boundary-less windowed resume — the projection must '
              'reset anchors its resident tail cannot vouch for',
        );
        final assistants = state.messages.whereType<AssistantMessage>();
        expect(
          assistants.last.usage.totalTokens,
          0,
          reason: 'the phantom pre-trim anchor stays reset through the refresh',
        );
      },
    );

    test('the twin: a fully-paged windowed resume keeps its vouchable '
        'anchors (the truncation curation is keyed to the cut head)', () async {
      final (_, resumed) = await resumedTailSession();

      // Page the whole chain resident: the branch reaches the file
      // root, so every anchor's generation context is rendered and
      // vouchable — the anchor must survive (UT-1 parity on a
      // windowed open).
      await resumed.ensureWholeLedgerResident();

      final branch = await resumed.getBranch();
      expect(branch, hasLength(804));
      expect(
        branch.first.parentId,
        isNull,
        reason: 'fixture check: the walk reached the true root',
      );

      final messages = await resumed.buildContextMessages();
      expect(
        messages.whereType<AssistantMessage>().last.usage.totalTokens,
        201798,
        reason: 'a vouchable anchor survives the projection curation',
      );
    });

    test(
      'a fresh post-resume anchor stays vouched — the truncation curation '
      'spares anchors appended since the open (no reverse divergence)',
      () async {
        final (_, resumed) = await resumedTailSession();
        expect(
          await resumed.ensureCompactionBoundaryResident(maxPages: 1),
          isFalse,
        );

        // The field sequence one turn later: the CLI resume zeroed the
        // loaded anchors, then the first live turn lands a REAL anchor
        // over the resident tail — the gate arms on IT (the last anchor
        // prices the whole request). Zeroing it in the engine's refresh
        // would collapse the engine basis under the gate basis: the
        // zero-pass silent loop gh-2237 fixed, in reverse.
        final state = AgentState(
          model: _model,
          messages: resetLoadedUsageAnchors(
            await resumed.buildContextMessages(),
          ),
        );
        final fresh = _assistant('fresh turn', anchorTokens: 640);
        await resumed.appendMessage(fresh);
        state.messages = [...state.messages, fresh];

        int basis(List<Message> messages) => estimateRequestTokens(
          messages,
          systemPrompt: state.systemPrompt,
          tools: state.tools,
        );
        final gateBasis = basis(state.messages);
        expect(gateBasis, 640, reason: 'the gate measures the fresh anchor');

        await refreshAgentState(resumed, state);

        final assistants = state.messages
            .whereType<AssistantMessage>()
            .toList();
        expect(
          assistants.last.usage.totalTokens,
          640,
          reason:
              'the fresh anchor is vouched by construction: its '
              'request was built from this projection\'s own output',
        );
        expect(
          assistants.first.usage.totalTokens,
          0,
          reason: 'the persisted pre-trim phantom stays reset',
        );
        expect(
          basis(state.messages),
          gateBasis,
          reason:
              'AC1 holds on the live-turn path too: the engine basis '
              'is the gate basis after a boundary-less windowed resume',
        );
      },
    );
  });

  group('UT-6 — gh-2759 AnchorBoundary: a fresh fold resets pre-fold '
      'anchors even on a mid-chain path (UT-03/UT-04 table)', () {
    /// The incident prefix: a windowed resume whose resident tail cut
    /// the head (mid-chain path), a fresh pre-fold usage anchor, then a
    /// checkpoint appended THIS open. Table axes: anchor position
    /// (pre/at/post boundary) × freshness (fresh/loaded) × prefix
    /// (complete/incomplete).
    Future<Session> windowedIncident({
      required bool appendPostBoundaryAnchor,
    }) async {
      final seed = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
      for (var i = 0; i < 800; i++) {
        await seed.appendMessage(UserMessage.text('m$i'));
      }
      await seed.appendMessage(
        _assistant(
          'looking',
          calls: [ToolCall(id: 'c1', name: 'read', arguments: const {})],
        ),
      );
      await seed.appendMessage(_result('c1', 'read', 'x' * 400));
      final meta = await seed.getMetadata();
      final resumed = await repo.open(meta, windowed: true);
      // The field sequence: the boundary walk exhausts maxPages — the
      // resident tail is a valid budget-truncated resume, the head is
      // non-resident (mid-chain path).
      expect(
        await resumed.ensureCompactionBoundaryResident(maxPages: 1),
        isFalse,
        reason: 'fixture check: maxPages exhaustion cuts the head',
      );
      // The live turn: fresh pre-fold anchor + checkpoint (this open).
      await resumed.appendMessage(
        _assistant('mid analysis', anchorTokens: 700),
      );
      await resumed.appendMessage(_assistant('wrapping up'));
      await resumed.appendMessage(UserMessage.text('now the report'));
      await resumed.appendCompactCheckpoint(
        firstRecordId: 'missing-head',
        lastRecordId: 'missing-head',
        text: 'checkpoint: folded',
        coversRecordIds: const [],
        flattenedRecordIds: const [],
      );
      if (appendPostBoundaryAnchor) {
        await resumed.appendMessage(
          _assistant('post-fold turn', anchorTokens: 90),
        );
      }
      return resumed;
    }

    Set<String> vouchedAnchors(List<Message> messages) => {
      for (final m in messages)
        if (m is AssistantMessage && m.usage.totalTokens > 0)
          m.content.whereType<TextContent>().map((b) => b.text).join(),
    };

    test('E3 — incomplete prefix × fresh boundary × fresh pre-boundary '
        'anchor: the anchor resets and the basis shrinks (AC3)', () async {
      final session = await windowedIncident(appendPostBoundaryAnchor: false);
      final branch = await session.getBranch();
      expect(
        branch.first.parentId,
        isNotNull,
        reason: 'fixture check: mid-chain path (head cut)',
      );
      final state = AgentState(
        model: _model,
        messages: await session.buildContextMessages(),
      );
      expect(
        vouchedAnchors(state.messages),
        isEmpty,
        reason:
            'the pre-fold fresh anchor cannot survive the fresh '
            'boundary — per-open freshness does not vouch a request '
            'the projection no longer renders',
      );
      expect(
        estimateContextTokens(state.messages).tokens,
        lessThan(700),
        reason:
            'AC3: post-fold estimate strictly below the pre-fold '
            '700 anchor on a shrinking projection',
      );
    });

    test(
      'E4 — incomplete prefix × fresh boundary × fresh post-boundary '
      'anchor: the anchor stays vouchable (AC4, gh-2237 preserved)',
      () async {
        final session = await windowedIncident(appendPostBoundaryAnchor: true);
        final state = AgentState(
          model: _model,
          messages: await session.buildContextMessages(),
        );
        expect(
          vouchedAnchors(state.messages),
          {'post-fold turn'},
          reason:
              'a genuine post-boundary anchor priced a request this '
              'projection produced — boundary invalidation stops at '
              'the boundary',
        );
      },
    );

    test('E3 twin — incomplete prefix × LOADED boundary × fresh anchor: '
        'the fresh anchor stays vouchable (the gh-2237 resume rule)', () async {
      // Boundary appended this open? No — the boundary must be LOADED:
      // append the checkpoint on the seed session, then resume and add
      // a fresh anchor without any new fold.
      final seed = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
      for (var i = 0; i < 12; i++) {
        await seed.appendMessage(UserMessage.text('m$i'));
      }
      await seed.appendCompactCheckpoint(
        firstRecordId: 'missing-head',
        lastRecordId: 'missing-head',
        text: 'checkpoint: folded',
        coversRecordIds: const [],
        flattenedRecordIds: const [],
      );
      final meta = await seed.getMetadata();
      final resumed = await repo.open(meta, windowed: true);
      await resumed.appendMessage(
        _assistant('fresh live turn', anchorTokens: 640),
      );
      final state = AgentState(
        model: _model,
        messages: await resumed.buildContextMessages(),
      );
      expect(
        vouchedAnchors(state.messages),
        {'fresh live turn'},
        reason:
            'no fold landed this open — the fresh anchor stays '
            'vouchable exactly as gh-2237 ruled (no reverse '
            'divergence)',
      );
    });

    test('complete prefix × fresh checkpoint: pre-boundary fresh anchors '
        'reset, post-boundary anchors survive (PF3 at the root)', () async {
      final session = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work'),
      );
      await session.appendMessage(UserMessage.text('ask'));
      await session.appendMessage(_assistant('pre-fold', anchorTokens: 800));
      await session.appendCompactCheckpoint(
        firstRecordId: 'nowhere',
        lastRecordId: 'nowhere',
        text: 'checkpoint: folded',
        coversRecordIds: const [],
        flattenedRecordIds: const [],
      );
      await session.appendMessage(_assistant('post-fold', anchorTokens: 60));
      final state = AgentState(
        model: _model,
        messages: await session.buildContextMessages(),
      );
      expect(vouchedAnchors(state.messages), {'post-fold'});
    });
  });
}

/// A [StructuredCompactorHooks] probe recording completed passes.
final class StructuredCompactorHooksProbe implements StructuredCompactorHooks {
  StructuredCompactorHooksProbe(this.passes);

  final List<StructuredCompactionPass> passes;

  @override
  void onDelta(String delta) {}

  @override
  void onPass(StructuredCompactionPass pass) => passes.add(pass);
}
