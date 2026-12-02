/// User-facing compaction trigger tuning (gh-2098): the `compaction:`
/// yaml keys override the gh-1742 `CompactionSettings.forWindow` curves.
///
/// gh-1742 shipped the hard-coded threshold policy — provider-usage
/// anchored estimates plus proportional headroom
/// (`reserve = min(65536, max(window ~/ 16, legacy curve))`). Three gaps
/// remained: the trigger is not user-configurable, the ~94% default
/// fires late on large-window model classes, and the only lever was
/// lying about the window (`agent.contextWindowCap` also moves the
/// over-window guard). This library adds the config seam:
///
/// - `compaction.triggerRatio` (0 < r < 1, e.g. 0.75): the trigger line
///   sits at `r × window` — the reserve becomes `window − floor(r ×
///   window)`, so EVERY window-derived consumer (both trigger channels,
///   the structured engine's gate, the ctx meter, the spill budget)
///   moves together through the one reserve value.
/// - `compaction.reserveTokens` / `compaction.keepRecentTokens`: direct
///   overrides of the forWindow curve outputs. `triggerRatio` and
///   `reserveTokens` are two spellings of the same knob (the trigger
///   line) — configuring both is a strict config error.
/// - Absent keys → the gh-1742 behavior byte-identically
///   ([applyCompactionTuning] returns the base instance untouched).
///
/// The default decision (documented in `docs/compaction.md` with the
/// benchmark note): the legacy gh-1742 curve stays the default — moving
/// every session to the 0.75–0.80 band multiplies compaction frequency
/// and cost; operators of large-window classes opt in per scope.
///
/// Pure Dart — no dart:io; the yaml surface parses in the CLI config
/// layer (`cli_config.dart`), the application is shared host wiring
/// (`host_wiring.dart`).
library;

import 'dart:math' as math;

import '../exceptions.dart';
import 'compaction.dart' show CompactionSettings;

/// The `compaction:` section's tuning keys (gh-2098). Null fields mean
/// "no opinion" — the forWindow curve stands.
final class CompactionTuning {
  /// Creates a tuning bundle; every field defaults to null (no
  /// override).
  const CompactionTuning({
    this.triggerRatio,
    this.reserveTokens,
    this.keepRecentTokens,
    this.softRatio,
    this.handOverMaxTokens,
    this.handOverHysteresisTurns,
  });

  /// Parses a raw `compaction:` yaml node into the tuning keys. Null
  /// node → null (the section is absent). Unknown keys (`engine`,
  /// `judgeBudgetSeconds`, future keys) are ignored here — the engine
  /// selector and the judge budget have their own parsers.
  ///
  /// Strict: a mistyped value or an out-of-range ratio is a
  /// [ConfigException] naming the key — a typo must surface at boot,
  /// never silently run the default policy (the `compaction:` section
  /// has been strict since issue #148).
  static CompactionTuning? fromSection(Object? node, {required String label}) {
    if (node == null) return null;
    if (node is! Map) {
      throw ConfigException('$label: compaction must be a map, got: $node');
    }
    final tuning = CompactionTuning(
      triggerRatio: _parseTriggerRatio(node['triggerRatio'], label: label),
      reserveTokens: _parseTokens(
        node['reserveTokens'],
        name: 'reserveTokens',
        label: label,
      ),
      keepRecentTokens: _parseTokens(
        node['keepRecentTokens'],
        name: 'keepRecentTokens',
        label: label,
      ),
      softRatio: _parseSoftRatio(node['softRatio'], label: label),
      handOverMaxTokens: _parseHandOverInt(node, 'maxTokens', label: label),
      handOverHysteresisTurns: _parseHandOverInt(
        node,
        'hysteresisTurns',
        label: label,
      ),
    );
    _validateExclusivity(
      tuning.triggerRatio,
      tuning.reserveTokens,
      label: label,
    );
    return tuning;
  }

  /// The trigger ratio: fire when the (anchored) context reaches this
  /// fraction of the effective window. Strictly between 0 and 1.
  final double? triggerRatio;

  /// The reserve override (the headroom the trigger fires before),
  /// bypassing the forWindow curve.
  final int? reserveTokens;

  /// The kept-recent region override, bypassing the forWindow curve.
  final int? keepRecentTokens;

  /// GOAL #2394 (D8/AC11): the post-run soft trigger line as a share of
  /// the window (0 < r < 1) — `compaction.softRatio`. Null → the hard line
  /// minus 5 % of the window (`hand_over_trigger.dart`).
  final double? softRatio;

  /// GOAL #2394 (D1 d/AC4): the merged hand-over call's output budget —
  /// `compaction.handOver.maxTokens`. Null → the adapter's 8192 default.
  final int? handOverMaxTokens;

  /// GOAL #2394 (D8/AC11): user turns the soft line stays muted after a
  /// compaction run — `compaction.handOver.hysteresisTurns`. Null → 3.
  final int? handOverHysteresisTurns;

  bool get isEmpty =>
      triggerRatio == null &&
      reserveTokens == null &&
      keepRecentTokens == null &&
      softRatio == null &&
      handOverMaxTokens == null &&
      handOverHysteresisTurns == null;

  /// The inverse of [isEmpty].
  bool get isNotEmpty => !isEmpty;

  /// The yaml/JSON map shape [fromSection] parses back (gh-2582): the
  /// round-trip form the queue-entry serializer, the `providersQueue:`
  /// yaml body writer, and the config `get` display all render. Only the
  /// configured keys appear — an empty tuning renders `{}`.
  Map<String, Object?> toMap() => {
    if (triggerRatio != null) 'triggerRatio': triggerRatio,
    if (reserveTokens != null) 'reserveTokens': reserveTokens,
    if (keepRecentTokens != null) 'keepRecentTokens': keepRecentTokens,
    if (softRatio != null) 'softRatio': softRatio,
    if (handOverMaxTokens != null || handOverHysteresisTurns != null)
      'handOver': {
        if (handOverMaxTokens != null) 'maxTokens': handOverMaxTokens,
        if (handOverHysteresisTurns != null)
          'hysteresisTurns': handOverHysteresisTurns,
      },
  };
}

/// Parses `compaction.triggerRatio` (gh-2098): null when absent; a
/// strictly-between-0-and-1 number otherwise; anything else is a strict
/// [ConfigException] — a typo must surface at boot, not silently keep
/// the legacy curve.
double? _parseTriggerRatio(Object? value, {required String label}) {
  if (value == null) return null;
  if (value is! num) {
    throw ConfigException(
      '$label: compaction.triggerRatio must be a number strictly '
      'between 0 and 1, got: $value',
    );
  }
  final ratio = value.toDouble();
  if (ratio <= 0 || ratio >= 1) {
    throw ConfigException(
      '$label: compaction.triggerRatio must be strictly between 0 and 1, '
      'got: $value',
    );
  }
  return ratio;
}

/// Parses a positive-int `compaction.<name>` token budget (gh-2098);
/// null when absent. Mirrors `parseJudgeBudgetSeconds` (issue #541 —
/// the pattern for `compaction.*` keys).
/// GOAL #2394: `compaction.softRatio` — a number strictly inside (0, 1).
double? _parseSoftRatio(Object? value, {required String label}) {
  if (value == null) return null;
  if (value is! num) {
    throw ConfigException(
      '$label: compaction.softRatio must be a number strictly between '
      '0 and 1, got: $value',
    );
  }
  final ratio = value.toDouble();
  if (ratio <= 0 || ratio >= 1) {
    throw ConfigException(
      '$label: compaction.softRatio must be strictly between 0 and 1, '
      'got: $value',
    );
  }
  return ratio;
}

/// GOAL #2394: one positive-int key of the nested `compaction.handOver:`
/// map (`maxTokens`, `hysteresisTurns`). Strict like the other keys; a
/// missing map or key means "no opinion".
int? _parseHandOverInt(Object? node, String key, {required String label}) {
  final handOver = (node as Map)['handOver'];
  if (handOver == null) return null;
  if (handOver is! Map) {
    throw ConfigException(
      '$label: compaction.handOver must be a map, got: $handOver',
    );
  }
  final value = handOver[key];
  if (value == null) return null;
  if (value is! int || value <= 0) {
    throw ConfigException(
      '$label: compaction.handOver.$key must be a positive int, got: $value',
    );
  }
  return value;
}

int? _parseTokens(
  Object? value, {
  required String name,
  required String label,
}) {
  if (value == null) return null;
  if (value is! int) {
    throw ConfigException(
      '$label: compaction.$name must be a positive int, got: $value',
    );
  }
  if (value <= 0) {
    throw ConfigException(
      '$label: compaction.$name must be positive, got: $value',
    );
  }
  return value;
}

void _validateExclusivity(
  double? triggerRatio,
  int? reserveTokens, {
  required String label,
}) {
  if (triggerRatio == null || reserveTokens == null) return;
  throw ConfigException(
    '$label: compaction.triggerRatio and compaction.reserveTokens are '
    'mutually exclusive — the ratio already fixes the trigger line; '
    'configure one of them',
  );
}

/// Merges the config scopes' tuning keys, deepest wins per key
/// (global `~/.fah/config.yaml` < `FA_COMPACTION__*` env < project
/// `.fah/config.yaml` — the same per-key stack the `tools:` section
/// uses; gh-2582 slots the env channel between the files and the queue
/// entry). Both absent → null; a merged pair that re-creates the
/// ratio+reserve conflict is a strict [ConfigException] (the scopes may
/// disagree).
CompactionTuning? mergeCompactionTuning({
  CompactionTuning? global,
  CompactionTuning? project,
  CompactionTuning? env,
}) {
  if (global == null && project == null && env == null) return null;
  final merged = CompactionTuning(
    triggerRatio:
        env?.triggerRatio ?? project?.triggerRatio ?? global?.triggerRatio,
    reserveTokens:
        env?.reserveTokens ?? project?.reserveTokens ?? global?.reserveTokens,
    keepRecentTokens:
        env?.keepRecentTokens ??
        project?.keepRecentTokens ??
        global?.keepRecentTokens,
    softRatio: env?.softRatio ?? project?.softRatio ?? global?.softRatio,
    handOverMaxTokens:
        env?.handOverMaxTokens ??
        project?.handOverMaxTokens ??
        global?.handOverMaxTokens,
    handOverHysteresisTurns:
        env?.handOverHysteresisTurns ??
        project?.handOverHysteresisTurns ??
        global?.handOverHysteresisTurns,
  );
  _validateExclusivity(
    merged.triggerRatio,
    merged.reserveTokens,
    label: 'resolved compaction tuning',
  );
  return merged;
}

/// Where the winning value of one tuning knob came from — the provenance
/// the `/compaction` line, `fa config get compaction.*` and
/// `fa config check` print (gh-2582 AC3, the `CapabilityWindowLayer`
/// pattern). `queueBlockUnset` = a queue block owns the session but
/// leaves THIS knob unset (no cross-scope mixing — the block belongs to
/// the model).
enum CompactionTuningLayer {
  queue,
  queueBlockUnset,
  env,
  project,
  global,
  default_;

  /// The label the provenance surfaces render.
  String get label => switch (this) {
    queue || queueBlockUnset => 'queue',
    env => 'env',
    project => 'project',
    global => 'global',
    default_ => 'default',
  };
}

/// The per-knob winning layer + effective tuning for one session
/// (gh-2582): the resolution product the provenance surfaces and the
/// wiring both consume.
final class CompactionTuningDecision {
  const CompactionTuningDecision._(this.tuning, this._sources);

  /// The effective tuning (null = every knob on the forWindow curve).
  final CompactionTuning? tuning;

  final Map<String, CompactionTuningLayer> _sources;

  /// The winning layer of one knob (`softRatio`, `triggerRatio`,
  /// `reserveTokens`, `keepRecentTokens`, `handOverMaxTokens`,
  /// `handOverHysteresisTurns`).
  CompactionTuningLayer source(String knob) =>
      _sources[knob] ?? CompactionTuningLayer.default_;
}

/// Resolves the tuning decision across the layers (gh-2582): queue entry
/// block > env > project > global. The queue block wins WHOLESALE — the
/// tuning belongs to the model, so a present block never mixes with the
/// file/env values (a fallback to the next entry switches the tuning
/// with the model). Without a winning block the layers merge per key
/// ([mergeCompactionTuning]).
CompactionTuningDecision compactionTuningDecision({
  CompactionTuning? queueEntry,
  CompactionTuning? env,
  CompactionTuning? project,
  CompactionTuning? global,
}) {
  const knobs = [
    'softRatio',
    'triggerRatio',
    'reserveTokens',
    'keepRecentTokens',
    'handOverMaxTokens',
    'handOverHysteresisTurns',
  ];
  if (queueEntry != null && queueEntry.isNotEmpty) {
    final values = <String, bool>{
      'softRatio': queueEntry.softRatio != null,
      'triggerRatio': queueEntry.triggerRatio != null,
      'reserveTokens': queueEntry.reserveTokens != null,
      'keepRecentTokens': queueEntry.keepRecentTokens != null,
      'handOverMaxTokens': queueEntry.handOverMaxTokens != null,
      'handOverHysteresisTurns': queueEntry.handOverHysteresisTurns != null,
    };
    return CompactionTuningDecision._(queueEntry, {
      for (final knob in knobs)
        knob: values[knob]!
            ? CompactionTuningLayer.queue
            : CompactionTuningLayer.queueBlockUnset,
    });
  }
  final merged = mergeCompactionTuning(
    global: global,
    project: project,
    env: env,
  );
  CompactionTuningLayer layer(
    String knob,
    bool Function(CompactionTuning) has,
  ) {
    if (env != null && has(env)) return CompactionTuningLayer.env;
    if (project != null && has(project)) return CompactionTuningLayer.project;
    if (global != null && has(global)) return CompactionTuningLayer.global;
    return CompactionTuningLayer.default_;
  }

  return CompactionTuningDecision._(merged, {
    for (final knob in knobs)
      knob: layer(
        knob,
        (t) => switch (knob) {
          'softRatio' => t.softRatio != null,
          'triggerRatio' => t.triggerRatio != null,
          'reserveTokens' => t.reserveTokens != null,
          'keepRecentTokens' => t.keepRecentTokens != null,
          'handOverMaxTokens' => t.handOverMaxTokens != null,
          _ => t.handOverHysteresisTurns != null,
        },
      ),
  });
}

/// The session's effective tuning for the consumers (the CLI gate, the
/// ctx meter, the hand-over trigger): the active queue entry's block
/// when it carries one, else the merged base (env > project > global).
CompactionTuning? resolveEffectiveCompactionTuning({
  CompactionTuning? queueEntry,
  CompactionTuning? base,
}) => (queueEntry != null && queueEntry.isNotEmpty) ? queueEntry : base;

/// The `/compaction` provenance lines (gh-2582 AC3, the
/// `CapabilityWindowLayer` pattern): one row per knob naming the winning
/// layer, prefixed by the window the lines scale from. Pure.
List<String> renderCompactionTuningProvenance({
  required CompactionTuningDecision decision,
  required int window,
}) {
  final tuning = decision.tuning;
  String row(String knob, Object? value, Object? fallback) {
    final layer = decision.source(knob).label;
    final shown = value ?? fallback;
    return '$knob = $shown ($layer)';
  }

  return [
    'compaction knobs (window $window):',
    row('softRatio', tuning?.softRatio, 'hard line − 5% of the window'),
    row('triggerRatio', tuning?.triggerRatio, 'forWindow curve'),
    row('reserveTokens', tuning?.reserveTokens, 'forWindow curve'),
    row('keepRecentTokens', tuning?.keepRecentTokens, 'forWindow curve'),
    row('handOver.maxTokens', tuning?.handOverMaxTokens, '8192'),
    row('handOver.hysteresisTurns', tuning?.handOverHysteresisTurns, '3'),
  ];
}

/// Applies the `compaction:` tuning keys over [base] (the resolved
/// forWindow curve, or a host's explicit settings pin) for a model whose
/// (conversation) window is [window].
///
/// Null/empty [tuning] returns [base] IDENTICALLY (same instance) —
/// unset config stays byte-for-byte legacy, the same contract
/// `resolveBenchCompactionSettings` ships.
///
/// The ratio converts to the reserve the trigger consumers already read:
/// `reserve = window − floor(ratio × window)`. `floor` keeps the line AT
/// or BELOW `r × window` — the configured ratio never fires later than
/// configured. The degenerate guards mirror
/// [CompactionSettings.forWindow] so the pipeline invariants survive any
/// override: a reserve over half the window (a ratio below ~0.5) clamps
/// to `window ~/ 4`, a keep over the window clamps to `window ~/ 2` — a
/// pass must always free tokens. Pure.
CompactionSettings applyCompactionTuning(
  CompactionSettings base, {
  required int window,
  CompactionTuning? tuning,
}) {
  if (tuning == null || tuning.isEmpty) return base;
  final ratio = tuning.triggerRatio;
  var reserveTokens = ratio != null
      ? window - (window * ratio).floor()
      : (tuning.reserveTokens ?? base.reserveTokens);
  var keepRecentTokens = tuning.keepRecentTokens ?? base.keepRecentTokens;
  if (reserveTokens >= window ~/ 2) {
    reserveTokens = math.max(128, window ~/ 4);
  }
  if (keepRecentTokens >= window) {
    keepRecentTokens = math.max(256, window ~/ 2);
  }
  return CompactionSettings(
    enabled: base.enabled,
    reserveTokens: reserveTokens,
    keepRecentTokens: keepRecentTokens,
  );
}
