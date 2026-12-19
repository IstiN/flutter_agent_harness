// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a BSD-style license found in the
// LICENSE file in the root directory of this source tree.

/// The structured engine's pass-receipt vocabulary: the progress surface
/// a host plugs into and the receipt record every pass emits.
///
/// Extracted from `engine.dart` (PR gh-2804's loc-gate lap): the library
/// aggregate must stay under the crap4dart `loc` cap, and this data
/// compartment has no engine state. `engine.dart` re-exports both names,
/// so existing imports keep resolving.
library;

import '../cache_policy.dart' show CompactionUsageTotals;

/// Progress surface for the structured engine.
abstract interface class StructuredCompactorHooks {
  /// The judge/summary stream tail (busy-row echo).
  void onDelta(String delta);

  /// A completed hide or checkpoint pass.
  void onPass(StructuredCompactionPass pass);
}

/// One hide or checkpoint pass outcome.
final class StructuredCompactionPass {
  const StructuredCompactionPass({
    required this.kind,
    required this.pass,
    required this.tokensBefore,
    required this.tokensAfter,
    required this.ok,
    this.error,
    this.judgeCalls = 0,
    this.hiddenCount = 0,
    this.summarizedCount = 0,
    this.summary,
    this.marginTokens,
    this.bandTokens,
    this.hideableRemaining,
    this.judgeInputEntries,
    this.judgeInputTokens,
    this.judgeElapsedMs,
    this.judgeLatched = false,
    this.basisReadTokens,
    this.durationMs,
    this.usage,
    this.handOver,
  });

  /// `'hand-over'` (GOAL #2394 merged pass), `'hide'`, `'hide-fallback'`,
  /// `'hide-lru'`, `'checkpoint'`,
  /// `'checkpoint-escalation'`, or `'skipped:judge-latch'`.
  final String kind;

  /// 1-based pass number within the run.
  final int pass;

  /// Estimated tokens before the pass.
  final int tokensBefore;

  /// Estimated tokens after the pass.
  final int tokensAfter;

  /// Whether the pass appended state.
  final bool ok;

  /// The error that failed the pass, when [ok] is `false`.
  final Object? error;

  /// LLM calls this pass consumed (AC5 instrumentation).
  final int judgeCalls;

  /// Records hidden this pass (hide passes).
  final int hiddenCount;

  /// Message records folded into the checkpoint (checkpoint passes).
  final int summarizedCount;

  /// The checkpoint text this pass wrote; `null` for hide passes.
  final String? summary;

  /// gh-2044 fragile-band escalation (optional metadata, never content):
  /// the settled margin `trigger - tokensBefore` that triggered the
  /// escalation pass. Null on every other pass kind.
  final int? marginTokens;

  /// gh-2044: the band the margin was measured against
  /// (`settings.reserveTokens`). Null on every other pass kind.
  final int? bandTokens;

  /// gh-2044: remaining hideable-entry count at escalation time — a
  /// diagnostic count only (the rejected "hides exhausted" gate must not
  /// grow back as a hidden precondition). Null on every other pass kind.
  final int? hideableRemaining;

  /// gh-2096 timeout diagnosis (judge-failure and probe receipts): the
  /// attempt shape — the rendered judge input's entry count. Null on
  /// every other pass kind.
  final int? judgeInputEntries;

  /// gh-2096: the rendered judge input's estimated token size. Null on
  /// every other pass kind.
  final int? judgeInputTokens;

  /// gh-2096: the wall-clock time the judged attempt consumed. Null on
  /// every other pass kind.
  final int? judgeElapsedMs;

  /// gh-2096: whether this pass was decided by the cross-run judge-health
  /// latch (a latched skip or a probe receipt). Never content — a count
  /// and a flag only, like the escalation metadata above.
  final bool judgeLatched;

  /// gh-2097: the upward basis jump this pass's post-append re-read
  /// revealed. A pass appends only shrinkers (hidden ranges, a
  /// checkpoint), so an after-count above its before-count is the
  /// session projection holding MORE than the in-memory view did at
  /// measurement time (a second writer appending between the two
  /// measurements) — a measurement-basis change, never a compaction
  /// regression. The report renders it as `basis re-read: +N` instead
  /// of a clamped `0 freed`. Null when the re-read landed on the same
  /// basis. A count only, never content.
  final int? basisReadTokens;

  /// gh-2101: the pass's wall-clock duration (milliseconds) — the
  /// one-line report's latency metric. Null on unmeasured receipts.
  final int? durationMs;

  /// gh-2101: the metered usage of the LM calls this pass consumed (call
  /// count, token breakdown, cost) — the details report's cost/cache-hit
  /// metrics. Null when the pass made no metered call (or no usage was
  /// reported).
  final CompactionUsageTotals? usage;

  /// GOAL #2394 (AC14): the merged hand-over pass's metrics (mode,
  /// bucket, real calls, cache, the hide list's buckets, nudges, budget
  /// retries). Null on every other pass kind.
  final HandOverPassMetrics? handOver;
}

/// The merged hand-over pass's report metrics (GOAL #2394 AC14): the mode,
/// the bucket, the REAL round-trip count and the hide list's buckets. A
/// provider that reports no usage leaves `[cacheHitRatio]` `null` — never a
/// fake zero (gh-2097).
final class HandOverPassMetrics {
  /// Creates the metrics.
  const HandOverPassMetrics({
    required this.bucket,
    required this.calls,
    required this.nudges,
    required this.budgetRetries,
    required this.hideList,
    required this.transfer,
    this.cacheHitRatio,
  });

  /// The mode the run chose — always `merged` for this pass.
  static const String mode = 'merged';

  /// `warm` while the S0 bucket's TTL held at call time, else `cold` (a
  /// signal, never a condition — E11).
  final String bucket;

  /// Real round-trips the logical call consumed (nudge and budget retry
  /// included).
  final int calls;

  /// Nudge round-trips (0 or 1).
  final int nudges;

  /// Output-budget retries (0 or 1).
  final int budgetRetries;

  /// The hide list's buckets as the report renders them
  /// (`HandOverDisposeVerdict.render`); `none` when the reply proposed
  /// nothing.
  final String hideList;

  /// `text` when a transfer text was persisted, `none` for a hide-only
  /// reply (E5).
  final String transfer;

  /// Share of input tokens served from cache across the call, `null`
  /// when the provider reported no usage.
  final double? cacheHitRatio;

  /// The one-line report form: `merged · bucket warm · calls 1 · cache
  /// 92% · hide list 2 snapped · nudges 0 · budget retries 0 · transfer
  /// text` (the cache term is omitted without usage).
  String render() => [
    mode,
    'bucket $bucket',
    'calls $calls',
    if (cacheHitRatio != null) 'cache ${(cacheHitRatio! * 100).round()}%',
    'hide list ${hideList == '' ? 'none' : hideList}',
    'nudges $nudges',
    'budget retries $budgetRetries',
    'transfer $transfer',
  ].join(' · ');
}
