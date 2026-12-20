// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// gh-2803 — the hide-fallback receipt must never flip measurement basis
/// mid-run. The field defect (session 01a288d1): the pass measured
/// `before` usage-anchored (~375k, the provider's own count), appended a
/// `hidden_range` — a projection boundary whose stale-anchor curation
/// resets every anchor at or before it (gh-2237/gh-2759) — and re-measured
/// `after` UNANCHORED: chars/4 scaled by the session's first-anchor
/// OverheadCalibration (~0.71) → a phantom 256k. The receipt rendered
/// `ok=true` across the cross-basis pair, the fragile-band escalation and
/// the classic fallback never engaged, and the session re-crossed the
/// trigger every turn — forever.
///
/// The contract pinned here:
/// - a pass receipt never pairs two different bases; any basis switch is
///   reported signed via `basisReadTokens` (negative = the anchor-loss
///   drop, positive = gh-2097's re-read growth);
/// - the run's settled basis stays on the provider-earned family — the
///   resident transcript carries it (the post-run live estimate and the
///   post-hide notice read the honest number, never the phantom);
/// - an honest thin margin reaches the fragile-band escalation the
///   phantom used to suppress;
/// - a ladder that ends still over the trigger exits with a NAMED
///   exhaustion reason instead of an unexplained `false`.
library;

import 'dart:async';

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

/// The judge-timeout storm of the incident session (#515): every call
/// dies — the deterministic fallback is the only hide the run gets.
Future<String?> _deadJudge(String ledger, [CancelToken? cancelToken]) =>
    Completer<String?>().future;

final class _Hooks implements StructuredCompactorHooks {
  final passes = <StructuredCompactionPass>[];

  @override
  void onDelta(String delta) {}

  @override
  void onPass(StructuredCompactionPass pass) => passes.add(pass);
}

void main() {
  late MemoryFileSystem fs;
  late JsonlSessionRepo repo;

  setUp(() {
    fs = MemoryFileSystem();
    repo = JsonlSessionRepo(fs: fs, sessionsRoot: '/sessions');
  });

  AgentState stateFor(List<Message> messages) {
    final state = AgentState(model: _model, messages: messages);
    // The incident session's first-anchor calibration (~0.71): the
    // unanchored re-derivation prices the context at ~71% of its
    // chars/4 heuristic — the phantom multiplier.
    state.overheadCalibration = const OverheadCalibration(0.7, measured: true);
    return state;
  }

  /// The 01a288d1 shape at test scale: a usage-anchored context just over
  /// the trigger (anchor 620, trailing ≈ 4 → basis ≈ 624 > 600), a deep
  /// pair just below the recency floor, filler pairs below it that the
  /// minimal fallback never needs to touch, and a protected two-record
  /// tail. The fallback hides the deep pair only (frees ~155 raw tokens ≥
  /// the 24-token `over`) — one pass, exactly like the field incident's
  /// 2-record batch — and the surviving raw tail stays well past the
  /// reserve, so the anchor still vouches for it. The appended
  /// `hidden_range` is a projection boundary: every anchor at or before
  /// it resets, so the after-read re-derives unanchored × 0.7 — the
  /// phantom.
  Future<(Session, AgentState)> incidentSession() async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await session.appendMessage(UserMessage.text('fix the crash'));
    await session.appendMessage(
      _assistant(
        'deep probe',
        calls: [ToolCall(id: 'c0', name: 'read', arguments: const {})],
      ),
    );
    await session.appendMessage(_result('c0', 'read', 'd' * 550));
    for (var i = 0; i < 8; i++) {
      await session.appendMessage(
        _assistant(
          'filler $i',
          calls: [ToolCall(id: 'f$i', name: 'grep', arguments: const {})],
        ),
      );
      await session.appendMessage(_result('f$i', 'grep', 'f' * 100));
    }
    // The context anchor: the provider's own price of the request that
    // produced this reply (~620) — the ONE basis the trigger armed on.
    await session.appendMessage(
      _assistant('anchored reply', anchorTokens: 620),
    );
    await session.appendMessage(_assistant('closing'));
    await session.appendMessage(UserMessage.text('go on'));
    final state = stateFor(await session.buildContextMessages());
    return (session, state);
  }

  test('T1: the fallback receipt stays on ONE basis and reports the flip '
      '— no phantom ok=true across anchored→unanchored', () async {
    final (session, state) = await incidentSession();
    // Fixture check: the armed basis is usage-anchored and over trigger.
    final armed = estimateRequestTokens(
      state.messages,
      calibration: state.overheadCalibration,
    );
    expect(armed, greaterThan(600), reason: 'fixture: anchored over trigger');

    final hooks = _Hooks();
    final compactor = StructuredCompactor(
      session: session,
      state: state,
      window: 800,
      settings: _settings,
      judge: _deadJudge,
      summarize: (request) async => SummarizationResult.failure('no ckpt'),
      checkpointPrompt: 'P',
      hooks: hooks,
      protectLastN: 2,
      attemptBudget: const Duration(milliseconds: 150),
    );

    // The honest outcome of the field shape: the pass frees ~215 tokens
    // (provider-scale; the raw pair is ~155) off an anchored ~624
    // context — the context genuinely drops below the trigger. (The
    // fiction called the same pass a ~350-token drop to the ~170s.)
    final settled = await compactor.run();
    expect(settled, isTrue);

    final fallbackPasses = hooks.passes
        .where((p) => p.kind == 'hide-fallback' && p.ok)
        .toList();
    expect(fallbackPasses, hasLength(1), reason: 'one fallback hide');
    final pass = fallbackPasses.single;

    // AC1: the boundary reset flipped the live basis — the receipt must
    // SAY so. The old code flagged upward jumps only; the downward
    // anchor-loss fiction passed silently.
    expect(
      pass.basisReadTokens,
      isNotNull,
      reason: 'gh-2803: a basis flip must be reported, not passed over',
    );
    expect(
      pass.basisReadTokens,
      isNegative,
      reason: 'the flip dropped the raw estimate — signed, negative',
    );

    // AC1: no cross-basis ok=true pair. The phantom after-read priced the
    // SAME transcript at ~71% of its raw heuristic — the receipt's
    // after-count must stay in the provider-earned family (within the
    // freed the pass actually bought), never collapse to the fiction.
    final ledgerFreed = 155; // the deep pair: assistant + ~550-char result.
    // The carry prices the removed pair at the family the run armed on:
    // the anchor sits ABOVE the raw heuristic in this fixture
    // (anchored ≈ 624 vs whole-transcript raw ≈ 405), so the honest
    // provider-scale freed is LARGER than the raw pair (~155 × ~1.54 ≈
    // 240) — and still far below the calibration fiction (~350-token
    // drop to the ~170s).
    expect(
      pass.tokensBefore - pass.tokensAfter,
      greaterThanOrEqualTo(ledgerFreed),
      reason:
          'the provider-earned family prices the removed pair at or '
          'above its raw size '
          '(got ${pass.tokensBefore} → ${pass.tokensAfter})',
    );
    expect(
      pass.tokensBefore - pass.tokensAfter,
      lessThan(300),
      reason:
          'the receipt pair must reflect what the pass removed '
          '(~$ledgerFreed raw, scaled to the anchored family), '
          'not the calibration fiction '
          '(got ${pass.tokensBefore} → ${pass.tokensAfter})',
    );

    // AC3: the model-facing number is honest. The old code left the
    // resident transcript unanchored × 0.7 — the post-hide notice, the
    // ctx meter and the next arming gate all read the phantom (~170s).
    // The carried provider-earned basis (~409) is what the model sees.
    final liveAfter = estimateRequestTokens(
      state.messages,
      calibration: state.overheadCalibration,
    );
    expect(
      liveAfter,
      greaterThan(600 - _settings.reserveTokens),
      reason:
          'gh-2803: the resident basis must not collapse below '
          'trigger − reserve on the phantom (got $liveAfter)',
    );

    // AC2/AC3: the honest thin margin reaches the fragile-band escalation
    // the phantom suppressed (the incident's fake 119k headroom said
    // "healthy" and skipped the deepener).
    expect(
      hooks.passes.where((p) => p.kind == 'checkpoint-escalation'),
      hasLength(1),
      reason:
          'the honest settled margin sits in the fragile band — '
          'the escalation must run',
    );
    // The summarizer is down in this fixture: the escalation reports its
    // failure by name instead of a fictional success.
    final escalation = hooks.passes.firstWhere(
      (p) => p.kind == 'checkpoint-escalation',
    );
    expect(escalation.ok, isFalse);
    expect(escalation.error, isA<CompactionException>());
  });

  test('T2: a ladder that ends still over the trigger exits with a named '
      'exhaustion reason, not a bare false', () async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await session.appendMessage(UserMessage.text('fix the crash'));
    await session.appendMessage(
      _assistant(
        'tiny probe',
        calls: [ToolCall(id: 'c0', name: 'read', arguments: const {})],
      ),
    );
    await session.appendMessage(_result('c0', 'read', 'd' * 300));
    await session.appendMessage(
      _assistant('anchored reply', anchorTokens: 620),
    );
    await session.appendMessage(
      _assistant(
        'fat tail',
        calls: [ToolCall(id: 'c1', name: 'read', arguments: const {})],
      ),
    );
    await session.appendMessage(_result('c1', 'read', 'x' * 3000));
    await session.appendMessage(UserMessage.text('go on'));
    final state = stateFor(await session.buildContextMessages());

    final hooks = _Hooks();
    final compactor = StructuredCompactor(
      session: session,
      state: state,
      window: 800,
      settings: _settings,
      judge: _deadJudge,
      summarize: (request) async => SummarizationResult.success('no fold'),
      checkpointPrompt: 'P',
      hooks: hooks,
      protectLastN: 2,
      maxCheckpointPasses: 0, // the checkpoint/escalation rungs are off.
      attemptBudget: const Duration(milliseconds: 150),
    );

    // The hideable ledger below the floor is one ~85-token pair; the
    // anchored basis (~1390 with the fat trailing pair) needs ~790. The
    // fallback hides everything it may, stays over the trigger, and the
    // run must fail LOUDLY with the exhaustion diagnostic — the loop
    // shape of 01a288d1 cannot re-arm silently.
    final settled = await compactor.run();
    expect(settled, isFalse, reason: 'still over the trigger — loud failure');

    // The fallback hid what it could (the ungated under-freed receipt).
    final fallbackPasses = hooks.passes
        .where((p) => p.kind == 'hide-fallback' && p.ok)
        .toList();
    expect(fallbackPasses, hasLength(1));
    // Then it found nothing hideable and named the largest remaining
    // record (issue #541 E1) — the escalation rung is off in this
    // fixture, so the run itself must carry the named outcome.
    expect(
      hooks.passes
          .where((p) => p.error.toString().contains('nothing hideable'))
          .toList(),
      hasLength(1),
    );
    expect(
      compactor.exitReason,
      isNotNull,
      reason: 'gh-2803: a false run names why (exhaustion diagnostic)',
    );
    expect(compactor.exitReason, contains('exhausted'));
    expect(compactor.exitReason, contains('trigger'));
  });

  /// A session whose provider-earned anchor prices the transcript
  /// HIGHER than its raw chars/4 heuristic (the overhead/real-tokenizer
  /// direction): the anchored basis sits above the raw estimate, so a
  /// raw (uncalibrated) removed-delta under-states what the pass really
  /// bought off the provider-earned basis.
  Future<(Session, AgentState)> mismatchedScaleSession({
    required int anchorTokens,
  }) async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await session.appendMessage(UserMessage.text('fix the crash'));
    await session.appendMessage(
      _assistant(
        'deep probe',
        calls: [ToolCall(id: 'c0', name: 'read', arguments: const {})],
      ),
    );
    await session.appendMessage(_result('c0', 'read', 'd' * 1200));
    for (var i = 0; i < 10; i++) {
      await session.appendMessage(
        _assistant(
          'filler $i',
          calls: [ToolCall(id: 'f$i', name: 'grep', arguments: const {})],
        ),
      );
      await session.appendMessage(_result('f$i', 'grep', 'f' * 100));
    }
    await session.appendMessage(
      _assistant('anchored reply', anchorTokens: anchorTokens),
    );
    await session.appendMessage(_assistant('closing'));
    await session.appendMessage(UserMessage.text('go on'));
    final state = stateFor(await session.buildContextMessages());
    return (session, state);
  }

  test('T3: the carried basis scales the removed delta to the anchored '
      'family — the raw heuristic delta must not under-report the freed '
      'tokens', () async {
    final (session, state) = await mismatchedScaleSession(anchorTokens: 900);
    // Fixture check: the anchor prices the transcript ~1.5× ABOVE its
    // raw chars/4 heuristic (anchored ≈ 904, whole-transcript raw ≈
    // 606) — the overhead/real-tokenizer direction. A removed delta
    // taken raw off the provider-earned basis under-states the freed
    // tokens by ~1/1.5 — the same family mismatch this PR closed at the
    // after-read, now on the carry arithmetic itself.
    final anchored = estimateContextTokens(state.messages).tokens;
    final rawWhole = estimateContextTokens(
      resetLoadedUsageAnchors(state.messages),
    ).tokens;
    expect(
      anchored / rawWhole,
      greaterThan(1.4),
      reason: 'fixture: the anchored family prices above raw',
    );

    final hooks = _Hooks();
    final compactor = StructuredCompactor(
      session: session,
      state: state,
      window: 800,
      settings: _settings,
      judge: _deadJudge,
      summarize: (request) async => SummarizationResult.failure('no ckpt'),
      checkpointPrompt: 'P',
      hooks: hooks,
      protectLastN: 2,
      attemptBudget: const Duration(milliseconds: 150),
    );

    final settled = await compactor.run();
    expect(settled, isTrue, reason: 'the honest carry settles the run');

    final pass = hooks.passes
        .where((p) => p.kind == 'hide-fallback' && p.ok)
        .first;
    expect(pass.tokensBefore, anchored, reason: 'the run armed on it');
    // The freed pair must be priced at the family the run armed on:
    // the raw heuristic delta (~295 here) scaled UP by the
    // anchored/raw ratio (~1.49) → ~440 freed, NOT the raw 295.
    final rawFreed = 295;
    final scaledFloor = (rawFreed * (anchored / rawWhole) * 0.9).round();
    final scaledCeil = (rawFreed * (anchored / rawWhole) + 25).round();
    expect(
      pass.tokensBefore - pass.tokensAfter,
      inInclusiveRange(scaledFloor, scaledCeil),
      reason:
          'gh-2803 follow-up: the carry must scale the removed delta '
          'to the anchored family '
          '(expected $scaledFloor..$scaledCeil, '
          'got ${pass.tokensBefore} → ${pass.tokensAfter} — '
          'a raw carry under-reports the freed tokens)',
    );
    // The flip note stays signed and negative, and the resident
    // transcript carries the honest number (never the phantom).
    expect(pass.basisReadTokens, isNotNull);
    expect(pass.basisReadTokens, isNegative);
    final liveAfter = estimateRequestTokens(
      state.messages,
      calibration: state.overheadCalibration,
    );
    expect(
      liveAfter,
      greaterThan(600 - _settings.reserveTokens),
      reason: 'the resident basis must not collapse to the phantom',
    );
  });
}
