/// The auto-compaction UI hooks — split out of `agent_cli.dart` to keep it
/// under the repo's 2800-line size gate. A facade library importing
/// `agent_cli.dart`, so the extensions reach the class's public/@internal
/// surface with no other change.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../agent/agent_loop.dart';
import '../agent/auto_compactor.dart';
import '../agent/empty_completion.dart';
import '../agent/message_cap.dart';
import '../cancel_token.dart';
import '../compaction/bench_trigger.dart';
import '../compaction/cache_policy.dart';
import '../compaction/compaction.dart';
import '../compaction/emergency_relief.dart';
import '../compaction/host_wiring.dart';
import '../compaction/newest_user_turn.dart';
import '../compaction/soft_window.dart';
import '../compaction/structured/continuation_notice.dart';
import '../compaction/token_estimation.dart';
import '../compaction/tuning.dart';
import '../compaction/tuning_env.dart';
import '../exceptions.dart';
import '../context.dart';
import '../memory/compaction_memory_hook.dart';
import '../memory/harness_llm_provider.dart';
import '../model_roles/model_roles.dart';
import '../probable_overflow.dart' show isProbableOverflowError;
import '../session/session_tree.dart';
import '../tools/checkpoint_tool.dart';
import '../trajectory/formatters.dart' show formatTokens;
import '../types.dart';

import 'agent_cli.dart';
import 'agent_cli_model_caps.dart';
import 'cli_config.dart' show loadProjectCompactionTuning;
import 'tui_theme.dart';

typedef ReportedPassDonePasses = ({bool reportedPass, int donePasses});
typedef ContinuedPassesRanLastFailure = ({
  bool continued,
  int passesRan,
  String? lastFailure,
});

/// gh-2759 receipt truth (PF2/AC2, UT-05): whether a completed pass may
/// honestly be reported as a no-op. Flat tokens + zero hides + zero
/// summaries is decisive ONLY when the pass appended nothing — a pass
/// that persisted a durable checkpoint (a structured hide, a
/// `compact_checkpoint`, a merged hand-over) changed the session file
/// even when the estimate did not move, and reporting it `no-op`
/// contradicts the durable state the next resume will load.
///
/// `structured·skipped-judge-latch` is the one structured label that
/// appends nothing (a designed skip, issue #2274), so it keeps the
/// flat-token no-op shape.
bool isNoOpCompactionPass(AutoCompactorPass pass) {
  if (!pass.ok) return false; // failures report as failures, never no-op
  final label = pass.fallback ?? '';
  final wroteState =
      label.startsWith('structured·') &&
      label != 'structured·skipped-judge-latch';
  if (wroteState) return false;
  return pass.tokensAfter == pass.tokensBefore &&
      pass.hiddenRecords == 0 &&
      pass.summarizedMessages == 0;
}

/// [AutoCompactorHooks] impl that drives the CLI TUI / stderr and the
/// diagnostic log file (`~/.fah/logs/fa.log`). One per run; cheap to
/// allocate.
/// The memory LLM slot resolution — an extension so agent_cli.dart stays
/// under the repo's 2800-line size gate.
/// The effective context window of the live model under the owner cap
/// (`agent.contextWindowCap`, issue #273): the compaction thresholds, the
/// ctx meter/footer, and the loop's over-window guard all key off this
/// basis — one clamp point ([effectiveContextWindow]), not one per
/// consumer. Lives in this part file so agent_cli.dart stays under the
/// 2800-line size gate.
///
/// Resolved through the shared host wiring (gh-1077): identical output to
/// the bare `effectiveContextWindow` call (no overhead, smol irrelevant
/// to the window), but the parity test compares THIS path against the
/// app's, so the semantics stay pinned in one place.
extension EffectiveContextWindow on AgentCli {
  /// Internal: shared across the agent_cli facade files.
  @internal
  int get cliEffectiveContextWindow => resolveCompactionHostWiring(
    mainModel: agent.state.model,
    contextWindowCap: config.contextWindowCap,
  ).window;
}

/// GOAL #2394: the live compaction settings live beside the effective
/// window they scale from (same library — a pure move out of the
/// size-gated agent_cli.dart).
extension EffectiveCompactionSettings on AgentCli {
  /// Compaction settings for the live model: the config override when the
  /// user pinned one, else pi's fixed defaults SCALED to the model window
  /// (`CompactionSettings.forWindow`) — the same rule the Flutter app
  /// applies. The fixed 20k-keep defaults are right for 128k windows but
  /// structurally prevent compaction on small models: with keep 20000 on
  /// an 8k-window model the compactor always "keeps" the whole transcript
  /// (nothing is older than the kept region), so an over-window guard can
  /// never be satisfied by compacting.
  ///
  /// Resolved through the shared host wiring (gh-1077): the CLI path and
  /// the app path must agree on window/reserve semantics, and the parity
  /// test pins that agreement — the window here is
  /// [effectiveContextWindow] under the owner cap, no overhead subtracted
  /// (the CLI carries no fixed request overhead).
  /// Internal: shared across the agent_cli facade files.
  @internal
  CompactionSettings get effectiveCompactionSettings {
    final wiring = resolveCompactionHostWiring(
      mainModel: agent.state.model,
      contextWindowCap: config.contextWindowCap,
      settingsOverride: config.compactionSettings,
      tuning: config.effectiveCompactionTuning,
    );
    // An explicit settings pin — or the gh-2098 `compaction:` tuning
    // keys, a user pin too — beats the bench env (gh-1604):
    // `FAH_COMPACT_TRIGGER_TOKENS` retunes the DEFAULTS for a bench run
    // — it must never silently rewrite a user-pinned section, including
    // `enabled: false` (the knob cannot re-enable compaction the user
    // switched off). Unset env = byte-identical base.
    final pinned =
        config.compactionSettings != null ||
        (config.effectiveCompactionTuning?.isNotEmpty ?? false);
    if (pinned) return wiring.settings;
    return resolveBenchCompactionSettings(
      wiring.settings,
      window: cliEffectiveContextWindow,
      env: environment,
    );
  }

  /// Test seam (gh-1604 rework): the compaction settings the live gates
  /// use — the explicit config pin when present, else the host defaults
  /// with the bench env knob composed.
  @visibleForTesting
  CompactionSettings get effectiveCompactionSettingsForTest =>
      effectiveCompactionSettings;

  /// `/compaction` (gh-2582 AC3): the effective tuning knobs + the
  /// winning layer per knob (queue / env / project / global / default) —
  /// the `CapabilityWindowLayer` provenance pattern applied to the
  /// tuning resolution.
  void printCompactionTuningSurface() {
    final project = _projectCompactionTuningForProvenance();
    final decision = compactionTuningDecision(
      queueEntry: config.providersQueueRuntime?.activeEntry?.compaction,
      env: parseCompactionEnvOverrides(environment),
      project: project,
      global: config.compactionTuning,
    );
    for (final line in renderCompactionTuningProvenance(
      decision: decision,
      window: cliEffectiveContextWindow,
    )) {
      io.writeln(line);
    }
  }

  /// The project-file tuning knobs for the provenance split (null when
  /// the project file does not override the knob — the merged
  /// [AgentCliConfig.compactionTuning] cannot name its layer itself).
  CompactionTuning? _projectCompactionTuningForProvenance() {
    try {
      return loadProjectCompactionTuning(env.cwd);
    } on ConfigException {
      return null;
    }
  }
}

extension MemoryLlmSlotResolution on AgentCli {
  /// Resolves the LLM slot for long-term-memory work PER CALL: the `memory`
  /// role, else `smol`, else the main model. The roles resolver is mutable
  /// (`/settings` pins chains mid-session), so caching would go stale.
  @internal
  HarnessLlmSlot? resolveMemoryLlmSlot() {
    final resolver = config.modelRolesResolver;
    final role =
        resolver?.resolveRole(memoryModelRole) ??
        resolver?.resolveRole(smolModelRole);
    if (role != null) return role;
    return (model: agent.state.model, stream: streamFunction);
  }
}

class _AutoCompactorCliHooks implements AutoCompactorHooks {
  _AutoCompactorCliHooks(this.cli, {required this.auto, this.exitRun = false});

  final AgentCli cli;

  /// Whether this run is the auto-trigger (vs the manual `/compact`): the
  /// report header names what happened — a manual compact must not read
  /// as "auto-compacted".
  final bool auto;

  /// The gh-2507 compact-on-exit pass: its receipt prints its own
  /// `compacted at exit` header (never reads as a mid-run auto fold) but
  /// follows the auto fold's one-line-by-default details rule — a
  /// full-details block for an exit pass would bury the headless log the
  /// same way the pre-gh-1636 report did.
  final bool exitRun;

  /// The passes [AutoCompactorHooks.onDone] closed the bracket with —
  /// 0 = the engine folded nothing (a quiet no-op for the exit pass).
  int donePasses = 0;

  /// Whether [onPass] rendered a real report block this run — the
  /// manual-compact no-op note must not fire over a printed report.
  bool reportedPass = false;

  DateTime? _lastDeltaPhase;
  String _compactionTail = '';

  /// Whether [onDelta] streamed dimmed summary bytes on the log face
  /// (gh-1433 E4): the next compaction-facing line closes the stream
  /// line first, so the report never glues onto the live summary.
  bool _deltaStreamed = false;

  /// Closes the E4 live-summary stream line (one newline on the primary
  /// channel) before the next compaction-facing output lands.
  void _closeDeltaStreamLine() {
    if (!_deltaStreamed) return;
    _deltaStreamed = false;
    cli.io.write('\n');
  }

  @override
  void onDelta(String delta) {
    // gh-1636: the summary being written is internal checkpoint text —
    // echoing every delta onto the headless log buries the actual reply
    // the same way the full report block did. Hidden by default; the
    // gh-1430 E3 tier-2 `… reasoning Ns` line (armed around the whole
    // compaction window) keeps the wait visible without the dump.
    // `tui.showCompactionDetails` restores the gh-1433 E4 live stream.
    if (cli.logIsUi) {
      if (!cli.config.showCompactionDetails) return;
      cli.io.write(cli.style.dim(cli.redactRendered(delta)));
      _deltaStreamed = true;
      return;
    }
    // Live tail of the summary being written, shown in the busy row so
    // compaction reads as work, not a hang. Throttled — deltas are hot.
    final merged = (_compactionTail + delta).replaceAll('\n', ' ');
    _compactionTail = _rollingTail(merged);
    final now = DateTime.now();
    final last = _lastDeltaPhase;
    if (last != null &&
        now.difference(last) < const Duration(milliseconds: 150)) {
      return;
    }
    _lastDeltaPhase = now;
    cli.pushBusyPhase('Compacting context… $_compactionTail');
  }

  @override
  void onAttemptStart(String label, int attempt, Duration budget) {
    _closeDeltaStreamLine();
    // A slow/dead summarizer endpoint must read as a bounded wait, not a
    // silent hang: name the endpoint being tried and its time cap.
    cli.tuiController?.setBusyPhase(
      'Compacting context… $label (attempt $attempt, '
      '${budget.inSeconds}s cap)',
    );
    _compactionTail = '';
    _lastDeltaPhase = null;
  }

  /// The last 60 chars of the merged tail (newlines flattened) — a helper
  /// so [onDelta] stays at the repo's CC gate.
  static String _rollingTail(String merged) =>
      merged.length > 60 ? merged.substring(merged.length - 60) : merged;

  @override
  void onPass(AutoCompactorPass pass) {
    _closeDeltaStreamLine();
    _runTokensBefore ??= pass.tokensBefore;
    // Honest pass accounting for the funnel's `passesRan` trim gate
    // (issue #2273): only pass receipts count — a zero-pass run (the
    // under-trigger short-circuit) leaves the counter untouched, so the
    // gate never reads non-runs as passes.
    cli.compactionPassesStarted++;
    // gh-2044: the escalation's numeric reason rides the diagnostic line
    // — counts only (settled tokens, margin, band, hideables left), never
    // rendered ledger/message content. Absent on every other pass kind,
    // so existing lines stay byte-identical.
    final escalationCounts = pass.marginTokens == null
        ? ''
        : 'margin=${pass.marginTokens} '
              'band=${pass.bandTokens} '
              'hideable-left=${pass.hideableRemaining ?? 0} ';
    if (pass.fallback == 'structured·skipped-judge-latch') {
      // Issue #2274: a DESIGNED judge-latch skip, not a failure — the
      // judge contributes nothing this run by design and the
      // deterministic hide's own receipt follows. Rendering the skip as
      // FAILED made fa.log read as a persistent compaction failure for
      // the whole probe window while sessions progressed fine.
      cli.logDiagnostic(
        'auto-compact pass ${pass.pass} judge-latch skip '
        'sid=${cli.logSid} '
        'tokens ${pass.tokensBefore}→${pass.tokensAfter} '
        'error=${pass.error ?? '-'}',
      );
      return;
    }
    if (!pass.ok) {
      // The pass failed: onBothRolesFailed already prints the user-facing
      // hint. Printing the success-looking "auto-compacted" line here
      // claimed context was summarized when nothing was.
      cli.logDiagnostic(
        'auto-compact pass ${pass.pass} FAILED sid=${cli.logSid} '
        'tokens ${pass.tokensBefore}→${pass.tokensAfter} '
        '$escalationCounts'
        'error=${pass.error ?? '-'}',
      );
      return;
    }
    if (pass.fallback == 'local-trim') {
      // Mechanical in-memory trim (summarizer down): honest wording, no
      // "summarized" claim.
      cli.io.writeln(
        '[context trimmed] ${pass.tokensBefore} → ${pass.tokensAfter} '
        'tokens (summarizer unavailable — kept the most recent messages '
        'locally; the session file keeps the full history)',
      );
      cli.logDiagnostic(
        'auto-compact pass ${pass.pass} local-trim sid=${cli.logSid} '
        'tokens ${pass.tokensBefore}→${pass.tokensAfter}',
      );
      return;
    }
    if (isNoOpCompactionPass(pass)) {
      // No-op pass (already compacted at the leaf): nothing changed —
      // stay quiet instead of printing a fake "N tokens summarized".
      // Honest zeros print only when nothing happened; a pass that hid
      // or summarized records prints even on a flat token estimate
      // (issue #438 E3).
      cli.logDiagnostic(
        'auto-compact pass ${pass.pass} no-op sid=${cli.logSid}',
      );
      return;
    }
    cli._printCompactionReport(
      pass,
      auto: auto || exitRun,
      headerLabel: exitRun ? 'compacted at exit' : null,
    );
    reportedPass = true;
    // The over-window badge: a real fold freed (or reshaped) the window
    // mid-run — the run is alive and continuing (issue #438 AC3). The
    // badge rides the busy row (the surface that repaints mid-run) until
    // the turn settles.
    if (auto) {
      cli.autoFoldCount++;
      cli.pushBusyPhase('Compacting context…');
    }
    cli.logDiagnostic(
      'auto-compact pass ${pass.pass} '
      'fallback=${pass.fallback ?? '-'} '
      'sid=${cli.logSid} '
      'tokens ${pass.tokensBefore}→${pass.tokensAfter} '
      '$escalationCounts'
      'ok=${pass.ok} error=${pass.error ?? '-'}',
    );
  }

  @override
  void onRetry(int attempt, int maxAttempts, Duration backoff, Object error) {
    _closeDeltaStreamLine();
    cli.io.writeln(
      'compaction transient error (attempt $attempt/$maxAttempts); '
      'retrying in ${backoff.inSeconds}s — $error',
    );
    cli.logDiagnostic(
      'compact retry sid=${cli.logSid} '
      'attempt=$attempt/$maxAttempts backoff=${backoff.inSeconds}s '
      'error=$error',
    );
  }

  /// The run's first pass's before-count — set by [onPass], read by
  /// [onDone] to compute the freed delta for the HEP end frame.
  int? _runTokensBefore;

  @override
  void onDone(int passes, int tokens, {String? reason}) {
    donePasses = passes;
    if (passes > 0) {
      cli.logDiagnostic(
        'auto-compact done sid=${cli.logSid} passes=$passes tokens=$tokens',
      );
    } else {
      // gh-2237: an `auto-compact start` line must never be the last
      // word. A zero-pass outcome is a terminal receipt too — the exit
      // reason (deciding gate + basis/trigger numbers, threaded from the
      // engine) states WHY nothing folded, on both surfaces (OQ2): the
      // diagnostic lane for post-mortems and a dim row for the user
      // (boot-cap defer precedent). The old `passes > 0` guard here
      // turned a gate/engine basis divergence into an unbounded silent
      // start loop.
      final why = reason ?? 'under-trigger basis (no fold ran)';
      cli.logDiagnostic(
        'auto-compact done sid=${cli.logSid} passes=0 (no-op: $why)',
      );
      _closeDeltaStreamLine();
      cli.io.writeln(
        cli.style.dim('[auto-compact] done passes=0 — no-op: $why'),
      );
    }
    // Backend agent mode (issue #155): close the compaction bracket once
    // per run with the net freed delta (clamped — a restamped estimator
    // can report a slightly larger after-count than the usage-anchored
    // before-count). Zero-pass runs (issue #2273): no pass receipt means
    // no before-count — the bracket still closes with freed 0, or the
    // next turn's time is attributed to a compaction that never ran.
    final before = _runTokensBefore;
    final freed = before == null ? 0 : before - tokens;
    cli.hep?.compactionEnd(freed < 0 ? 0 : freed);
    _runTokensBefore = null;
  }

  /// Returns a user-facing hint for a compaction failure, pointing at the
  /// `smol` role config when the summarization model hit a provider limit.
  /// Moved here from agent_cli.dart (2800-line gate) — used only by the
  /// hooks' failure reporting.
  String _compactionFailureHint(Object error) {
    final text = error.toString();
    if (text.contains('usage limit') ||
        text.contains('access_terminated_error') ||
        text.contains('rate limit') ||
        text.contains('429')) {
      return '$error\n\n'
          'Compaction uses the `smol` role model (see `roles.smol` in '
          '~/.fah/config.yaml). The current smol model/provider returned '
          'the error above. Switch it to a model/key with available quota, '
          'e.g. via `/settings` → Agent models, or edit ~/.fah/config.yaml.';
    }
    return text;
  }

  @override
  void onBothRolesFailed(Object lastError) {
    final hint = _compactionFailureHint(lastError);
    cli.io.writeln('compaction both roles failed: $hint');
    cli.io.writeln(
      'compaction both roles failed; the agent cannot make progress '
      'until you switch models (e.g. `/model`) or start a new session '
      '(`/new`).',
    );
  }
}

/// Test seam for the compaction receipt surface (gh-2237): drives the
/// hooks' [AutoCompactorHooks.onDone] exactly as a compactor would, so
/// the zero-pass terminal receipt is unit-testable without a compactor
/// run (same pattern as `logDiagnosticForTest`).
@visibleForTesting
extension AgentCliCompactionDoneForTest on AgentCli {
  void compactionDoneForTest(int passes, int tokens, {String? reason}) {
    _AutoCompactorCliHooks(
      this,
      auto: true,
    ).onDone(passes, tokens, reason: reason);
  }
}

/// The busy-row phase push (issue #653): a plain passthrough. The busy
/// row names the CURRENT activity — `Compacting context…` while the fold
/// runs, then the post-fold handback (`''`) clears the marker the moment
/// the compaction finishes, and later tool/stream labels stay marker-free.
/// The «[auto-compacted · continuing]» badge used to be appended to every
/// label here, so after any fold the row led with the stale marker for
/// the rest of the run (owner screenshot: `[auto-compacted ×7 · c…` over
/// active tool work). The badge lives on the status row only
/// (`statusLine`, until the turn settles — issue #438 AC3).
extension AgentCliBusyPhase on AgentCli {
  /// Pushes a phase label onto the TUI busy row.
  @internal
  void pushBusyPhase(String phase) {
    busyPhasesForTest.add(phase);
    tuiController?.setBusyPhase(phase);
  }
}

/// Auto/manual compaction run methods (moved from agent_cli.dart under the
/// repo's 2800-line size gate). Same library, so private state is in scope.

/// Formats the in-chat compaction report block (issue #276): tokens
/// before → after, freed count/percent, WHICH ENGINE did the summarizing
/// (the `smol`/`main` role — review major 3: a report that doesn't name
/// the engine can't be judged), how many records were hidden vs
/// summarized, and — when the pass actually wrote summary text — the
/// summary in a fenced block so the user can eyeball — and copy — what
/// the transcript was condensed to. A pass with no summary text (all
/// evictions went to hide, or the model returned blank — issue #578)
/// omits the block: an empty ```-fence says nothing and reads as a bug.
/// Pure; [_AgentCliCompactionReportPrinter.print] renders it.
///
/// gh-1636: the internal checkpoint text is debug output, not
/// conversation. By default ([details] false) the report is ONE short
/// marker line — `auto-compacted · ENGINE: N → M tokens (F freed ·
/// P%)`; the `records:` line and the fenced summary only render with
/// `details: true` (the `tui.showCompactionDetails` opt-in, or the
/// manual `/compact` — the on-demand expansion). The summary itself is
/// never lost: it stays in the session file, reachable via
/// `compact_expand`.
List<String> formatCompactionReport(
  AutoCompactorPass pass, {
  required bool auto,
  bool details = false,
  String? headerLabel,
}) {
  // gh-2097 + gh-2803: the freed/percent/basis-note segment — extracted so
  // the CRAP ratchet keeps the printer's cyclomatic complexity under the
  // repo gate (the sign-aware flip note added five branches).
  final outcome = _reportOutcome(pass);
  final engine = pass.fallback == null ? '' : ' · ${pass.fallback}';
  final passSuffix = pass.pass == 1 ? '' : ' · pass ${pass.pass}';
  // gh-2507: an exit pass names itself (`compacted at exit`) instead of
  // borrowing the auto or manual voice; [headerLabel] null keeps the
  // legacy two-voice header byte-identically.
  final header =
      '${headerLabel ?? (auto ? 'auto-compacted' : 'compacted')}'
      '$engine$passSuffix';
  // gh-2101: the pass's wall-clock duration rides the one-line report —
  // slow-path regressions visible at a glance, absent on unmeasured
  // passes (byte-identical legacy lines).
  final duration = formatPassDuration(pass.durationMs);
  final durationSuffix = duration == null ? '' : ' · $duration';
  // gh-1636: the default report — one line, no checkpoint text.
  if (!details) {
    return [
      '$header: ${pass.tokensBefore} → ${pass.tokensAfter} tokens '
          '($outcome)$durationSuffix',
    ];
  }
  final summary = pass.summary?.trim();
  return [
    header,
    'tokens: ${pass.tokensBefore} → ${pass.tokensAfter} ($outcome)',
    // gh-2101: the metered LLM work — call count, duration, cost and the
    // cache-hit share (cache 0% stays visible: the regression signal).
    ?_llmMetricsLine(pass),
    // GOAL #2394 (AC14): the merged hand-over pass's metrics line.
    if (pass.handOver case final metrics?) 'hand-over: ${metrics.render()}',
    // Issue #673 AC3: the local-trim valve frees tokens WITHOUT hiding
    // session records or folding a summary — a bare "0 hidden · 0
    // summarized" next to a big freed count cannot describe a real
    // compaction. Name the in-memory drop so the line is truthful for
    // BOTH engines.
    if (pass.droppedMessages > 0)
      'records: ${pass.droppedMessages} dropped (in-memory) · '
          '${pass.hiddenRecords} hidden · '
          '${pass.summarizedMessages} summarized'
    else
      'records: ${pass.hiddenRecords} hidden · '
          '${pass.summarizedMessages} summarized',
    if (summary != null && summary.isNotEmpty) ...[
      'summary:',
      '```',
      _balanceSummaryFences(summary),
      '```',
    ],
  ];
}

/// gh-2097 + gh-2803: the report's freed/percent segment with the signed
/// basis-flip note.
///
/// A restamped estimator can report a slightly larger after-count (same
/// clamp as onDone's HEP end frame): "-30 freed" reads as a bug. An upward
/// basis jump renders EXPLICITLY — the pass appended only shrinkers, so an
/// after-count above the before-count is the session projection holding
/// more than the in-memory view did at measurement time (a second writer),
/// not a compaction regression; «0 freed · 0%» used to read the first
/// honest measurement as one. A NEGATIVE value is the anchor-loss drop
/// (the boundary reset re-derived the after-count unanchored), so the
/// note renders the sign instead of gluing `+` onto a minus, and a flip
/// pass that ALSO freed tokens shows both — the honest relief (the
/// receipt pair is same-basis) and the basis switch.
String _reportOutcome(AutoCompactorPass pass) {
  final freedRaw = pass.tokensBefore - pass.tokensAfter;
  final freed = freedRaw < 0 ? 0 : freedRaw;
  final pct = pass.tokensBefore == 0
      ? 0
      : (freed * 100 / pass.tokensBefore).round();
  final basisNote = pass.basisReadTokens == null
      ? null
      : pass.basisReadTokens! < 0
      ? 'basis re-read: ${formatTokens(pass.basisReadTokens)}'
      : 'basis re-read: +${formatTokens(pass.basisReadTokens)}';
  return basisNote == null
      ? '$freed freed · $pct%'
      : freed > 0
      ? '$freed freed · $pct% · $basisNote'
      : basisNote;
}

/// gh-2101: the details report's `llm:` line — the pass's metered work:
/// call count, duration, cost (when the provider prices it) and the
/// cache-hit share (`cacheRead / (input + cacheRead + cacheWrite)`, zero
/// stays visible). `null` when the pass made no metered call.
String? _llmMetricsLine(AutoCompactorPass pass) {
  final usage = pass.usage;
  if (usage == null || usage.calls == 0) return null;
  final parts = <String>[
    usage.calls == 1 ? '1 call' : '${usage.calls} calls',
    ?formatPassDuration(pass.durationMs),
    if (usage.costUsd > 0) '\$${usage.costUsd.toStringAsFixed(4)}',
    if (usage.cacheHitRatio case final ratio?)
      'cache ${(ratio * 100).round()}% '
          '(${formatTokens(usage.cacheReadTokens)}/'
          '${formatTokens(usage.inputTokens + usage.cacheReadTokens + usage.cacheWriteTokens)} tok)',
  ];
  return 'llm: ${parts.join(' · ')}';
}

/// gh-1755: balances unclosed code fences in compaction summaries so the
/// outer closing fence does not toggle markdown rendering into verbatim
/// code (an LLM summary that ends mid-fence used to swallow every row
/// the report rendered after it).
String _balanceSummaryFences(String summary) {
  final fencePattern = RegExp(r'^\s*```');
  final fenceCount = summary.split('\n').where(fencePattern.hasMatch).length;
  if (fenceCount.isOdd) {
    return '$summary\n```';
  }
  return summary;
}

/// Renders [formatCompactionReport] through the styled transcript writer
/// so both line mode and the TUI see the same block.
extension _AgentCliCompactionReportPrinter on AgentCli {
  void _printCompactionReport(
    AutoCompactorPass pass, {
    required bool auto,
    String? headerLabel,
  }) {
    // gh-2632: this funnel renders exactly the `compacted:`/
    // `auto-compacted:`/`compacted at exit:` marker events (failed,
    // no-op and local-trim passes return above) — the exit line's
    // compactions counter counts the same events the log shows.
    runUsage.countCompaction();
    final lines = formatCompactionReport(
      pass,
      auto: auto,
      details: !auto || config.showCompactionDetails,
      headerLabel: headerLabel,
    );
    final header = lines.first;
    final body = lines.sublist(1);
    io.writeln(style.teal('● $header'));
    for (final line in body) {
      io.writeln(line == '```' ? style.dim(line) : line);
    }
  }
}

extension AgentCliCompactionRun on AgentCli {
  /// The engine this session's compaction runs use — the live settings
  /// override, the config choice, else the default (issue #287). The ONE
  /// resolution the factory and the record-tag sync share.
  CompactionEngine get _activeCompactionEngine =>
      config.liveCompactionEngine ??
      config.compactionEngine ??
      CompactionEngine.structured;

  /// GOAL #2394 (D6/E37): record tags ride the wire ONLY under the
  /// structured engine. Synced at every prompt (the settings hub can flip
  /// the engine live); a flip drops the request snapshot — the projection
  /// the previous engine's requests described is no longer the one the
  /// next request sends (one cache invalidation at the switch).
  /// Internal: shared across the agent_cli facade files.
  @internal
  void syncRecordTags() {
    // gh-2411: the loop's soft-window regime keys off the SAME reserve
    // the compaction trigger uses. A late-wirable knob carrying a
    // closure, so every request reads the live settings (tuning can
    // change mid-session); unset = the window itself is the line.
    agent.windowReserveTokens = () => effectiveCompactionSettings.reserveTokens;
    final enabled = _activeCompactionEngine == CompactionEngine.structured;
    if (agent.recordTagsEnabled == enabled) return;
    agent.recordTagsEnabled = enabled;
    agent.invalidateRequestSnapshot(
      'compaction engine switched to ${_activeCompactionEngine.name}',
    );
  }

  /// Test seam: the compaction pass counter — a zero-pass run (issue
  /// #2273) must leave it untouched so the funnel's `passesRan` trim
  /// gate never counts runs that executed no pass.
  @visibleForTesting
  int get compactionPassesStartedForTest => compactionPassesStarted;

  /// Runs the auto-compaction when the live transcript crosses the
  /// threshold. Returns whether a compaction pass actually ran and
  /// succeeded — the over-window guard's auto-continuation keys off this
  /// to resume only when the window was really freed.
  ///
  /// Gate order (gh-2411 × gh-2423): the under-window soft-window skip,
  /// the regime's hide-only relief, then the near-limit notice — silent
  /// in the regime by that very order — then the hard/soft trigger. A
  /// trigger runs exactly one pass and reports its hides exactly once
  /// ([emitPostHideNotice]).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<bool> maybeAutoCompact({
    bool forceE1Pass = false,
    bool postRun = false,
    void Function()? onTriggered,
  }) async {
    final session = this.session;
    if (session == null) return false;
    if (agent.state.messages.isEmpty) return false;
    // An aborted turn gets no fresh compaction pass (issue #1085 round-2
    // review): the sticky abort flag used to belt-throw CancelledException
    // out of the post-run compaction and print a spurious `error:` line
    // after the abort was already reported. The over-window guard simply
    // re-fires on the next turn if the transcript is still too big.
    if (runAbortRequested) return false;
    // The same request-size basis as the loop's over-window guard and the
    // status-line meter (transcript + system-prompt/tool-schema overhead
    // when unanchored) — the threshold must trip on what the next request
    // actually carries.
    final tokens = liveRequestTokens();
    // gh-2411: the soft window skips every automatic pass while the
    // estimate is UNDER the window — no trim can reach the trigger, so
    // the pre-flight, the post-run fold and the over-window funnel all
    // stand down here (ONE warning per session) instead of thrashing
    // relief on every turn.
    if (_skipCompactionSoftWindow()) return false;
    // ...and at or over the window (in the regime) the pass is the
    // hide-only relief — the owner's live test: skipping there grew the
    // context to 114% with no pass ever running.
    // gh-2763: the failed-turn recovery framing wraps the soft-window
    // relief too — the regime's hide-only cut IS the recovery pass, so
    // the announce must fire when it will actually run (never on the
    // skip branches below), and the outcome line reads the verdict.
    if (_softWindow) {
      return _softWindowRelief(tokens, onTriggered: onTriggered);
    }
    // gh-2423 C3: the honest near-limit notice rides the trigger's own
    // basis, ahead of the hard/soft gates — once per compaction cycle.
    // It sits AFTER both regime branches on purpose (gh-2411 × gh-2423):
    // in the soft-window regime it is SILENT — the regime's ONE warning
    // per session already named the only real fix, and "compaction will
    // fold older records" would be false where no fold can land under
    // the window. The latch stays armed: the first crossing outside the
    // regime is still the cycle's one notice.
    await maybeEmitNearLimitNotice(tokens);
    // gh-1680 AC4: the additive message-count trigger — a model with a
    // learned cap compacts when the live count reaches `cap − margin`,
    // BEFORE the request, even when the token trigger is untouched. The
    // gate also consumes the one-shot E1 pass a cap-unknown refusal
    // armed (PR #1695).
    final model = agent.state.model;
    final trigger = _autoCompactTrigger(
      forceE1Pass: forceE1Pass,
      postRun: postRun,
      tokens: tokens,
    );
    if (trigger == null) return false;
    // gh-2763: the failed-turn recovery announce fires only when a pass
    // will actually run — the caller's framing wraps the pass exactly.
    onTriggered?.call();
    pushBusyPhase('Compacting context…');
    logDiagnostic('auto-compact start sid=$logSid tokens=$tokens');
    // gh-2423 C3: the hide snapshot the post-hide notice counts against.
    final knownHiddenRanges = hiddenRangeIdsIn(await session.getEntries());
    try {
      // gh-1729 review: when the E1 one-shot pass is the trigger, the
      // funnel's own re-check cannot see it (a cap-UNKNOWN model has no
      // learned cap to trip `_overMessageCap`, and the transcript sits
      // under the token trigger) — without `force` the pass would be
      // consumed and the funnel would silently no-op. Forced only at the
      // pre-flight ([beginUserPrompt], `forceE1Pass`): the pass's
      // contract is a compaction BEFORE the next user request; the
      // post-run fold keeps its shipped no-op-when-under-trigger
      // behavior.
      await runAutoCompact(
        '[auto-compacted]',
        force: trigger.e1PassPending,
        softTriggered: trigger.soft,
      );
    } finally {
      // Hand the busy row back to the run even when the compaction throws
      // or is cancelled (issue #1085): a stale 'Compacting context…'
      // over the streamed turn reads as a compaction hang.
      pushBusyPhase('');
    }
    // [runAutoCompact] reports '[auto-compacted]' only on success; treat
    // the transcript size as the source of truth for the caller.
    // Issue #1085 M2a: continuation success = the transcript FITS THE
    // WINDOW now, not "any reduction". A reduce-but-still-over pass used
    // to read as success, the guard re-fired on the retried turn, and the
    // one-shot resume budget was burned on a transcript that still could
    // not be sent.
    final after = liveRequestTokens();
    // gh-2423 C3: exactly one honest post-hide notice per hide pass.
    await emitPostHideNotice(
      knownHiddenRanges: knownHiddenRanges,
      tokensBefore: tokens,
      tokensNow: after,
    );
    // PR #1695: success needs BOTH dimensions — a pass that only shrinks
    // tokens while the message count still trips the cap gate is not a
    // success; the caller retries relief and the funnel reports
    // exhaustion instead of silently re-arming a pass every turn.
    // Issue #2264: both dimensions are re-measured POST-RUN through the
    // shared pure verdict — the pre-run `overCap` snapshot is stale by
    // here (a relieved run used to fail this check on the stale flag,
    // the funnel's second attempt no-oped, and the gh-1914 valve plus
    // its false "still ~N vs W" verdict fired on a now-HEALTHY
    // transcript). The re-check PEEKS the current count against the
    // learned cap and never touches the one-shot E1 pass: the pre-run
    // gate above already consumed it where it fired, and a measurement
    // must not spend relief. `passesRan: 1` — this criterion is only
    // evaluated after a pass actually ran.
    return overWindowReliefVerdict(
          afterTokens: after,
          window: cliEffectiveContextWindow,
          messageCapTriggered: messageCapTriggerReached(
            agent.state.messages.length,
            modelCaps.learnedCapFor(model),
          ),
          passesRan: 1,
        ) ==
        OverWindowReliefVerdict.success;
  }

  /// The trigger decision of one automatic pass (gh-1680 AC4, gh-2259,
  /// GOAL #2394 AC11/D8): `null` = no pass runs. The decision rides the
  /// same gates, in the same order, as before it was extracted; the only
  /// consuming call ([_messageCapGateReached]) stays inside the forced
  /// E1 branch.
  _AutoCompactTrigger? _autoCompactTrigger({
    required bool forceE1Pass,
    required bool postRun,
    required int tokens,
  }) {
    final model = agent.state.model;
    final e1PassPending =
        forceE1Pass &&
        modelCaps.isPremptivePassPending(model.provider, model.id);
    // gh-2259: the CONSUMING gate is legal only where the armed pass
    // will actually EXECUTE — a forced run (the pre-flight,
    // `forceE1Pass`). The post-run and over-window folds run unforced:
    // the gate's one-shot take consumed an armed pass there, the
    // unforced run executed zero passes (the engine short-circuits under
    // the token trigger), and the next request re-learned the refusal
    // the hard way. Unforced folds consult the LEARNED-CAP dimension
    // only — the armed pass stays armed for the next pre-flight, which
    // consumes it with `force: true` (the gh-1729 peek discipline).
    final overCap = e1PassPending
        ? _messageCapGateReached()
        : messageCapTriggerReached(
            agent.state.messages.length,
            modelCaps.learnedCapFor(model),
          );
    final hard =
        shouldCompact(
          tokens,
          cliEffectiveContextWindow,
          effectiveCompactionSettings,
        ) ||
        overCap;
    // GOAL #2394 (AC11/D8): the POST-RUN soft line arms the merged
    // hand-over alone — in the [soft, hard) band, muted by the hysteresis
    // for N user turns after any run. The pre-flight and the over-window
    // guard stay hard-only: the hard guard is never suppressed.
    handOverTrigger.tune(
      hysteresisTurns:
          config.effectiveCompactionTuning?.handOverHysteresisTurns,
    );
    final soft =
        !hard &&
        postRun &&
        handOverTrigger.softReached(
          tokens: tokens,
          window: cliEffectiveContextWindow,
          settings: effectiveCompactionSettings,
          softRatio: config.effectiveCompactionTuning?.softRatio,
        );
    if (!hard && !soft) return null;
    return _AutoCompactTrigger(
      hard: hard,
      soft: soft,
      e1PassPending: e1PassPending,
    );
  }

  /// The gh-1680 message-count gate: the known-cap pre-emptive trigger,
  /// or the one-shot E1 pass a cap-unknown refusal armed (consumed here
  /// so it fires exactly once per refusal). CONSUMING — gh-2259: call
  /// ONLY from a path that runs a FORCED compaction when it returns true
  /// (the `e1PassPending` branch of [maybeAutoCompact]). Unforced
  /// post-run/funnel folds execute zero passes and must not touch the
  /// pass; the boot-cap decision peeks with [_messageCapGatePending].
  bool _messageCapGateReached() {
    final model = agent.state.model;
    return messageCapTriggerReached(
          agent.state.messages.length,
          modelCaps.learnedCapFor(model),
        ) ||
        modelCaps.takePremptivePass(model.provider, model.id);
  }

  /// The non-consuming twin of [_messageCapGateReached]: same compound
  /// gate, but the armed E1 one-shot pass is only PEEKED
  /// ([ModelCaps.isPremptivePassPending]), never removed. gh-1729 review:
  /// the boot-cap DECISION must not spend the pass — the lazy defer
  /// branch returns without running a compaction, and a pass consumed
  /// there is silently dropped (the next request rides out uncapped and
  /// re-learns the refusal the hard way — exactly what the pass exists to
  /// avoid). The pass fires (and is consumed) where a compaction actually
  /// runs: the first turn's pre-flight, or the boot's synchronous
  /// over-window last resort.
  bool _messageCapGatePending() {
    final model = agent.state.model;
    return messageCapTriggerReached(
          agent.state.messages.length,
          modelCaps.learnedCapFor(model),
        ) ||
        modelCaps.isPremptivePassPending(model.provider, model.id);
  }

  /// The shared request-size estimate for compaction decisions (see
  /// [estimateRequestTokens]): identical basis to the status-line meter
  /// and the loop guard — the session's overhead calibration included
  /// (gh-2411), so the three never disagree on an unanchored request.
  /// Internal: shared across the agent_cli facade files.
  @internal
  int liveRequestTokens() => estimateRequestTokens(
    agent.state.messages,
    systemPrompt: agent.state.systemPrompt,
    tools: agent.state.tools,
    calibration: agent.state.overheadCalibration,
  );

  /// The calibrated fixed overhead of the live request (system prompt +
  /// tool schemas) on the same basis.
  int _liveOverheadTokens() => estimateRequestTokens(
    const [],
    systemPrompt: agent.state.systemPrompt,
    tools: agent.state.tools,
    calibration: agent.state.overheadCalibration,
  );

  /// gh-2411: whether the live session sits in the SOFT-WINDOW regime
  /// ([softWindowRegime]) — the fixed request overhead plus the newest
  /// user turn already reaches the compaction trigger, so no trim can
  /// ever land a request under the window.
  bool get _softWindow => softWindowRegime(
    messages: agent.state.messages,
    systemPrompt: agent.state.systemPrompt,
    tools: agent.state.tools,
    window: cliEffectiveContextWindow,
    reserveTokens: effectiveCompactionSettings.reserveTokens,
    calibration: agent.state.overheadCalibration,
  );

  /// The soft window's answer for every automatic compaction entry point
  /// (gh-2411 + the owner's live test): `true` = skip — the regime holds
  /// AND the honest estimate is still UNDER the window (no trim can ever
  /// reach the trigger; the owner's rule: the window is a soft target
  /// there, a user turn trimmed away on every step is the worse failure).
  /// The FIRST sighting of the regime in a session prints ONE visible
  /// warning naming the real fix; later sightings stay silent.
  ///
  /// `false` at or over the window even in the regime: the request is
  /// over the window, and skipping there too is what let the owner's
  /// session grow to 114% with no pass ever running — the callers then
  /// run the hide-only relief ([_softWindowRelief]) instead.
  bool _skipCompactionSoftWindow() {
    if (!_softWindow) return false;
    // The FIRST sighting of the regime in the session is warned about,
    // under the window or not — the fix it names is the only real one.
    if (softWindowNotice.shouldWarn(
      session?.cachedId,
      text: 'soft-window:$cliEffectiveContextWindow',
    )) {
      final overhead = _liveOverheadTokens();
      // The regime's REAL arithmetic (windowBelowFixedOverhead): overhead
      // + the never-dropped newest user turn >= trigger. The warning
      // states what actually holds — a fat newest turn alone can cross
      // the trigger with M < N, so the old "window is below the fixed
      // request overhead" wording could state a false condition (the
      // review's honest-numbers contract).
      final turn = newestRealUserTurnIndex(agent.state.messages);
      final turnTokens = turn < 0
          ? 0
          : estimateTokens(agent.state.messages[turn]);
      logDiagnostic(
        'soft window sid=$logSid window=$cliEffectiveContextWindow '
        'overhead≈$overhead (estimate) — while the regime holds, automatic '
        'compaction runs only at the window (hide-only relief)',
      );
      io.writeln(
        tuiWarning(
          'warning: context window $cliEffectiveContextWindow cannot take a '
          'trim below its trigger — fixed request overhead ≈$overhead '
          'tokens + the newest user turn ≈$turnTokens tokens already reach '
          'it (estimated from the system prompt, tool schemas and the '
          'turn); raising the window or disabling tools is the only fix; '
          'automatic compaction is skipped while the context stays under '
          'the window',
        ),
      );
    }
    return liveRequestTokens() < cliEffectiveContextWindow;
  }

  /// gh-2411 (owner live test): in the regime, AT OR OVER the window the
  /// automatic pass is the hide-only, LM-free relief — the same one the
  /// loop guard runs — never an LM summarization pass. The newest user
  /// turn is carried verbatim (the gh-2411 invariant). Returns whether
  /// the relief freed tokens. A pass that frees nothing is BOUNDED: it
  /// re-runs only after the transcript changed
  /// ([softWindowReliefNoOpAt]) — never a per-prompt retry.
  ///
  /// gh-2423 C3: the relief's hide reports ITSELF — [_runEmergencyRelief]
  /// emits the one post-hide notice of the pass (`relief` delivery).
  /// [maybeAutoCompact] returns here, before its own hide snapshot and
  /// notice, so the pass is never reported twice; a pass that hid
  /// nothing prints none.
  Future<bool> _softWindowRelief(
    int tokens, {
    Session? session,
    void Function()? onTriggered,
  }) async {
    // gh-241 follow-up #5 (F3/R6): the relief is an in-memory cut — an
    // UNMEASURED estimate never makes it, at the first prompt's pre-flight
    // as little as at boot. The request goes out as is (provider truth
    // decides); the answer anchors the session and the NEXT pre-flight
    // runs the measured pass.
    if (!agent.state.overheadCalibration.measured) {
      logDiagnostic(
        'soft window relief skipped sid=$logSid tokens≈$tokens (estimate) '
        '— unmeasured estimate never cuts content; the request goes out '
        'as is',
      );
      return false;
    }
    final length = agent.state.messages.length;
    if (softWindowReliefNoOpAt == length) {
      logDiagnostic(
        'soft window relief skipped sid=$logSid — the last pass freed '
        'nothing at this transcript length',
      );
      return false;
    }
    // gh-2763: the announce fires only after every skip branch — a
    // pass will actually run now.
    onTriggered?.call();
    final relieved = await relieveOverWindow(
      agent.state.messages,
      session: session,
    );
    if (relieved == null || liveRequestTokens() >= tokens) {
      softWindowReliefNoOpAt = length;
      return false;
    }
    softWindowReliefNoOpAt = null;
    return true;
  }

  /// gh-1425 AC3 (the resume boot cap, lazy rework): a resumed session
  /// whose projected context is over the compaction trigger must never
  /// make the OPEN itself wait on an LM summarization pass (the goal_builder
  /// and yoclip incidents: 3.5-minute boot caps read as hung opens and
  /// were killed — every reopen re-paid them). Two regimes:
  ///
  /// - over the WINDOW: no request can ever be sent — the mechanical
  ///   local-trim valve caps INSTANTLY (milliseconds, zero LM calls);
  ///   the durable LM compaction happens through the normal paths.
  /// - over the TRIGGER but inside the window: the next request is legal
  ///   as-is, so boot defers — the first turn's pre-flight
  ///   ([maybeAutoCompact] runs before every prompt) owns the durable
  ///   compaction BEFORE any user work continues. The meter idles at the
  ///   honest pre-cap number (≤100%). Also runs on mid-REPL session
  ///   switches (same detonation class).
  ///
  /// Degradation (AC5) rides the shared [AutoCompactorFactory] pipeline: a
  /// summarizer failure falls to the existing local-trim valve with its
  /// visible `[context trimmed]` note, so the next request is still ≤
  /// window and the boot survives any failure — the catch below only
  /// backstops unexpected throws (a broken session must still boot), and
  /// it notes the crash VISIBLY (dim, transcript-diagnosable) instead of
  /// only in the diagnostic log: a silently crashed cap reads exactly like
  /// the pre-fix over-window idle state.
  /// Idempotent (kill/resume mid-pass): a failed pass appends nothing, so
  /// the next boot re-runs the gate from the same state.
  /// gh-241 follow-up #5 (F3/R5): an in-memory cut at resume leaves a
  /// DURABLE receipt in the session file (`context_trim_receipt`: the
  /// site, the before/after estimates, the dropped count). The file keeps
  /// every record anyway — now it also says that the LIVE context was
  /// cut, by what and how much; a restart replays and re-trims
  /// identically. Best-effort: a failed append only skips the receipt.
  Future<void> _appendTrimReceipt(
    Session session, {
    required String site,
    required int tokensBefore,
    int? dropped,
  }) async {
    try {
      await session.appendCustomEntry(
        customType: 'context_trim_receipt',
        data: {
          'site': site,
          'tokens_before_est': tokensBefore,
          'tokens_after_est': liveRequestTokens(),
          'dropped_messages': ?dropped,
          'recorded_at': DateTime.now().toUtc().toIso8601String(),
        },
      );
    } on Object catch (error) {
      logDiagnostic('context trim receipt failed sid=$logSid: $error');
    }
  }

  /// gh-241 follow-up #5 (F3): an in-memory cut must never hand the
  /// provider a context that OPENS on an assistant or tool fragment — its
  /// user turn is gone, several APIs refuse the shape, and the model reads
  /// the missing turns as lost history. Leading non-user messages are
  /// dropped (logged with the count); the cut itself is logged by the
  /// caller.
  void _dropLeadingNonUserMessages(String site) {
    final messages = agent.state.messages;
    var leading = 0;
    while (leading < messages.length && messages[leading] is! UserMessage) {
      leading++;
    }
    if (leading == 0) return;
    agent.state.messages = messages.sublist(leading);
    persistedCount = agent.state.messages.length;
    logDiagnostic(
      '$site sid=$logSid — dropped $leading leading non-user '
      'message(s) so the request opens on a user turn',
    );
  }

  /// The two-phase open's owner-half (gh-2764 AC1): runs the deferred
  /// resume boot cap ONCE, and only for the OWNER — a viewer stands down
  /// with zero cap effects (no provider call, no trim receipt, no
  /// compaction record). Called right after every lease-claim point
  /// (interactive boot, headless gate, wire-serve boot, /session
  /// switch).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> capResumedContextIfOwner() async {
    if (!resumeCapPending) return;
    resumeCapPending = false;
    final session = this.session;
    if (session == null) return;
    if (viewer != null) {
      logDiagnostic(
        'resume boot cap skipped sid=$logSid — viewer attachment; the '
        'driving owner owns compaction',
      );
      return;
    }
    await capResumedContext(session);
  }

  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> capResumedContext(Session session) async {
    final tokens = _resumeCapOpeningTokens();
    if (tokens == null) return;
    if (await _bootCapSoftWindowRelief(tokens, session)) return;
    if (await _bootCapOverWindowTrim(tokens, session)) return;
    if (tokens <= cliEffectiveContextWindow) {
      // Over the TRIGGER but inside the window: the next request is
      // legal AS-IS — an LM summarization pass here costs minutes at a
      // moment the user is watching a session open (the yoclip open:
      // 194k tokens, a 3.5-minute boot cap the owner read as a hang).
      // Defer the durable compaction to the first turn's pre-flight
      // ([maybeAutoCompact] runs before every prompt): the cap still
      // lands BEFORE any user work continues, just without blocking the
      // open. The meter idles at the honest pre-cap number (≤100%).
      logDiagnostic(
        'resume boot cap deferred sid=$logSid tokens=$tokens '
        '(inside the window — the first-turn pre-flight owns the '
        'durable compaction)',
      );
      // gh-1729 review: the deferred regime gets a visible receipt like
      // every other compaction decision on this path — a meter idling
      // just under the trigger with nothing happening reads as a stalled
      // boot without it.
      io.writeln(
        style.dim(
          '[resume] context over the compaction trigger (~$tokens tokens, '
          'inside the window) — compaction deferred to the first message',
        ),
      );
      return;
    }
    await _bootCapCompaction(tokens, session);
  }

  /// The live token figure the resume boot cap acts on, or `null` when
  /// it has nothing to do (an empty or aborted transcript, under the
  /// trigger, or the under-window soft-window skip).
  int? _resumeCapOpeningTokens() {
    if (agent.state.messages.isEmpty) return null;
    if (runAbortRequested) return null;
    final tokens = liveRequestTokens();
    final overCap = _messageCapGatePending();
    if (!shouldCompact(
          tokens,
          cliEffectiveContextWindow,
          effectiveCompactionSettings,
        ) &&
        !overCap) {
      return null;
    }
    if (_skipCompactionSoftWindow()) return null;
    return tokens;
  }

  /// The soft-window branch of the boot cap: an unmeasured estimate
  /// never cuts; a measured over-window request takes the LM-free
  /// relief and reports what it really cut. `true` = handled.
  Future<bool> _bootCapSoftWindowRelief(int tokens, Session session) async {
    if (!_softWindow) return false;
    if (!agent.state.overheadCalibration.measured) {
      return _bootCapUnmeasured(tokens);
    }
    return _bootCapMeasuredRelief(tokens, session);
  }

  /// The unmeasured half: the first request goes out untrimmed.
  bool _bootCapUnmeasured(int tokens) {
    logDiagnostic(
      'resume boot cap skipped sid=$logSid tokens≈$tokens (estimate) — '
      'unmeasured estimate never cuts content; the first request goes '
      'out untrimmed',
    );
    return true;
  }

  /// The measured half: over the window, the LM-free relief runs.
  Future<bool> _bootCapMeasuredRelief(int tokens, Session session) async {
    if (tokens < cliEffectiveContextWindow) return false;
    if (!await _softWindowRelief(tokens, session: session)) return false;
    await _reportBootCapRelief(tokens, session);
    return true;
  }

  /// What the boot cap's relief really did — visible either way (F3):
  /// an in-memory cut leaves no session record beyond its receipt, and
  /// the provider never gets a context that opens on an orphaned
  /// assistant/tool fragment.
  Future<void> _reportBootCapRelief(int tokens, Session session) async {
    _dropLeadingNonUserMessages('resume boot cap soft-window relief');
    if (reliefCutContent) {
      logDiagnostic(
        'resume boot cap soft-window relief sid=$logSid '
        'tokens≈$tokens -> ≈${liveRequestTokens()} (estimate; the live '
        'context was cut in memory — a receipt is in the session)',
      );
      await _appendTrimReceipt(
        session,
        site: 'resume boot cap soft-window relief',
        tokensBefore: tokens,
      );
      return;
    }
    logDiagnostic(
      'resume boot cap soft-window relief sid=$logSid '
      'tokens≈$tokens -> ≈${liveRequestTokens()} (estimate; the '
      'figure moved with its basis — nothing was cut from the live '
      'context)',
    );
  }

  /// Over the window itself: the mechanical local trim valve (the LM
  /// pass is the last resort, in [_bootCapCompaction]). `true` = trimmed
  /// and reported.
  Future<bool> _bootCapOverWindowTrim(int tokens, Session session) async {
    // Over the window itself: no request can ever be sent, and an LM
    // compaction pass here takes minutes on slow summarizers (the
    // goal_builder incident: a 3.5-minute boot cap read as a hung open
    // and was killed — every reopen re-paid it). Apply the mechanical
    // local-trim valve INSTANTLY instead: the boot completes in
    // milliseconds, the meter lands under the trigger, and the durable
    // LM compaction happens through the normal paths (the next prompt's
    // pre-flight or an explicit /compact). The session file keeps every
    // record — a restart replays and re-trims identically.
    if (tokens > cliEffectiveContextWindow) {
      final trimmed = localTrimValve(
        messages: agent.state.messages,
        reason: 'the resumed transcript exceeded the context window',
        window: cliEffectiveContextWindow,
        settings: effectiveCompactionSettings,
        overheadTokens: _liveOverheadTokens(),
      );
      if (trimmed != null) {
        agent.state.messages = trimmed.messages;
        persistedCount = agent.state.messages.length;
        _dropLeadingNonUserMessages('resume boot cap local-trim');
        final after = liveRequestTokens();
        logDiagnostic(
          'resume boot cap local-trim sid=$logSid tokens≈$tokens '
          '-> ≈$after (estimate; dropped ${trimmed.dropped})',
        );
        await _appendTrimReceipt(
          session,
          site: 'resume boot cap local-trim',
          tokensBefore: tokens,
          dropped: trimmed.dropped,
        );
        io.writeln(
          style.dim(
            '[resume] the restored context (~$tokens tokens) exceeded the '
            '$cliEffectiveContextWindow-token window — trimmed locally to '
            '~$after tokens; the full history stays in the session file '
            '(run /compact for an LLM summary)',
          ),
        );
        return true;
      }
    }
    // The valve found nothing droppable (a degenerate single-message
    // window): fall through to the LM pass below as the last resort.
    return false;
  }

  /// The boot cap's one compaction pass — over the window, nothing left
  /// to trim mechanically; a failure is reported and retried before the
  /// next turn.
  Future<void> _bootCapCompaction(int tokens, Session session) async {
    pushBusyPhase('Compacting context…');
    logDiagnostic('resume boot cap start sid=$logSid tokens=$tokens');
    try {
      await runAutoCompact('[auto-compacted]', session: session);
    } on CancelledException {
      rethrow;
    } on Object catch (error) {
      logDiagnostic('resume boot cap failed sid=$logSid: $error');
      io.writeln(
        style.dim(
          '[resume] boot compaction failed: $error — the session stayed '
          'over-window; compaction retries before the next turn',
        ),
      );
    } finally {
      pushBusyPhase('');
    }
  }

  /// gh-1425 AC4 (the budget-guarded restore at checkpoint auto-close): a
  /// real user turn ends a checkpoint detour WITHOUT a rewind — the full
  /// detour history stays live, and the next `checkpoint` call auto-closes
  /// the stale mark mid-run. Whatever that restored context now carries
  /// must respect the same budget the boot cap gates on: when the live
  /// request sits over the compaction trigger (window − reserve), the
  /// remainder is compacted HERE — mid-run, inside the auto-closing tool
  /// call — and the loop adopts the capped transcript at the next turn
  /// boundary ([CheckpointRewindController.requestContextResync]), so no
  /// request ever rides the uncapped restore. Degradation (AC5) rides the
  /// same pipeline as everywhere else: summarizer failure → local-trim
  /// valve → `[context trimmed]`; an unexpected throw still boots/keeps
  /// the run alive with a visible dim note (the pre-flight re-fires before
  /// the next turn either way).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<void> guardCheckpointRestoreBudget(
    CheckpointAutoCloseReason reason,
    CheckpointState checkpoint,
  ) async {
    final tokens = _checkpointRestoreGuardTokens(reason);
    if (tokens == null) return;
    if (_softWindow &&
        tokens >= cliEffectiveContextWindow &&
        await _softWindowRelief(tokens)) {
      return;
    }
    await _compactRestoredCheckpointContext(tokens);
  }

  /// The live token figure the checkpoint restore guard acts on, or
  /// `null` when there is nothing to guard (not a user-turn auto-close,
  /// no session or transcript, an aborted run, under the compaction
  /// trigger, or the under-window soft-window skip).
  int? _checkpointRestoreGuardTokens(CheckpointAutoCloseReason reason) {
    if (reason != CheckpointAutoCloseReason.userTurn) return null;
    if (session == null) return null;
    if (agent.state.messages.isEmpty) return null;
    if (runAbortRequested) return null;
    final tokens = liveRequestTokens();
    if (!shouldCompact(
      tokens,
      cliEffectiveContextWindow,
      effectiveCompactionSettings,
    )) {
      return null;
    }
    // gh-2411: the soft-window regime stands down here too — and at or
    // over the window (in the regime) the pass is the hide-only relief.
    if (_skipCompactionSoftWindow()) return null;
    return tokens;
  }

  /// The guard's one compaction pass and its report (the loop adopts
  /// the capped transcript at the next turn boundary).
  Future<void> _compactRestoredCheckpointContext(int tokens) async {
    pushBusyPhase('Compacting context…');
    logDiagnostic(
      'checkpoint restore budget guard start sid=$logSid tokens=$tokens',
    );
    try {
      await runAutoCompact('[auto-compacted]');
      // The compaction replaced state.messages MID-RUN: arm the resync so
      // the next turn boundary swaps the loop's stale context for the
      // capped one — the remainder rides no over-budget request.
      checkpoints.requestContextResync();
      // Honest receipt: name the outcome, not the intent — a pass that
      // stayed over the trigger (huge keep region, degenerate overhead)
      // must not read as capped.
      final after = liveRequestTokens();
      io.writeln(
        style.dim(
          shouldCompact(
                after,
                cliEffectiveContextWindow,
                effectiveCompactionSettings,
              )
              ? '[checkpoint] detour closed over the compaction trigger '
                    '($tokens tokens) — compaction ran but the context stayed '
                    'over the trigger ($after); it retries before the next turn'
              : '[checkpoint] detour closed over the compaction trigger '
                    '($tokens tokens) — context auto-compacted before the '
                    'next request',
        ),
      );
    } on CancelledException {
      rethrow;
    } on Object catch (error) {
      logDiagnostic(
        'checkpoint restore budget guard failed sid=$logSid: $error',
      );
      io.writeln(
        style.dim(
          '[checkpoint] restore compaction failed: $error — compaction '
          'retries before the next turn',
        ),
      );
    } finally {
      pushBusyPhase('');
    }
  }

  /// `/compact` manual override: same AutoCompactor pipeline as the
  /// auto-trigger, but unconditional — honours the user's explicit ask
  /// even when the threshold isn't crossed.
  @internal
  Future<void> runManualCompact() async {
    final session = this.session;
    if (session == null) return;
    // gh-2764 (AC2, defence in depth): a viewer never compacts the
    // owner's session — the central gate refuses /compact, and this
    // guard keeps any future caller honest too.
    if (viewer != null) {
      io.writeln(tuiError(viewerCommandRefusal('/compact')));
      return;
    }
    if (agent.state.messages.isEmpty) {
      io.writeln('nothing to compact');
      return;
    }
    // An explicit /compact is a fresh user intent (issue #1085 round-1):
    // it overrides a stale abort marker from an earlier stopped run.
    runAbortRequested = false;
    pushBusyPhase('Compacting context…');
    final before = liveRequestTokens();
    // gh-2423 C3: a manual hide is a hide — the model gets the same
    // honest numbers.
    final knownHiddenRanges = hiddenRangeIdsIn(await session.getEntries());
    try {
      final reported = (await runAutoCompact('[compacted]')).reportedPass;
      await emitPostHideNotice(
        session: session,
        knownHiddenRanges: knownHiddenRanges,
        tokensBefore: before,
        tokensNow: liveRequestTokens(),
      );
      if (!reported && liveRequestTokens() >= before) {
        // A no-op manual /compact (already compacted at the leaf) prints no
        // report block — say why instead of looking like a silent hang.
        // A run that DID report (or trimmed) never gets the note: its
        // receipt is already on screen, and a tiny transcript can free
        // nothing while still really compacting.
        io.writeln(
          style.dim(
            'nothing to compact — every message is already summarized or '
            'the transcript is at its smallest',
          ),
        );
      }
    } on CancelledException {
      // Compaction-ONLY interrupt (issue #1085 round-2 review): Ctrl+C
      // during a bare /compact stops the compaction, not the session —
      // a dim receipt, no `error:` line, the REPL keeps working.
      io.writeln(style.dim('compaction interrupted'));
    } finally {
      pushBusyPhase('');
    }
  }

  /// Builds the per-host smol/main summarizers and runs the shared
  /// [AutoCompactor]. Used by both [maybeAutoCompact] (gated by
  /// [shouldCompact]) and [runManualCompact] (unconditional), plus the
  /// resume boot cap (which passes the session explicitly — at boot
  /// `session` is not assigned yet). Returns whether a pass reported
  /// success (a rendered report block).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<ReportedPassDonePasses> runAutoCompact(
    String label, {
    Session? session,
    bool force = false,
    bool softTriggered = false,
    bool mergedHandOver = true,
    Duration? attemptBudgetOverride,
  }) async {
    // The user's explicit stop wins over any compaction (issue #1085
    // round-1): the abort must not merely cancel the IN-FLIGHT pass — it
    // must not be answered with a FRESH pass either (an aborted run's
    // post-fold, a relief retry after a cancelled relief). The engines
    // report cancelled summarizers as failed passes, so the funnel cannot
    // see this off the return value; the sticky flag can.
    _throwIfUserAborted();
    // Backend agent mode (issue #155): bracket the run so the supervisor
    // sees why a turn stalled. Pre-flight runs carry the upcoming turn id
    // (the following agent_start reuses it). The end frame comes from
    // [_AutoCompactorCliHooks.onDone] — every structured-engine terminal
    // path fires it, so even a zero-pass run closes the bracket (issue
    // #2273). Classic-engine early returns and user cancellation can still
    // bypass it. The pass counter increments per pass receipt in [onPass],
    // not here.
    hep?.compactionStart();
    // User-wired compaction cancellation (issue #1085 M3): a compaction
    // can run 15-30 min (pre-flight, mid-run relief, post-run) and the
    // run's own token does not exist for two of those windows — Ctrl+C
    // used to be a no-op for the whole duration. The token is also
    // LINKED to the live run token when one exists (mid-run relief), so
    // `agent.abort()` cancels the in-flight summarizer too. Explicit
    // aborts only: the run idle watchdog is suspended around relief and
    // never cancels through here.
    final abort = CancelTokenSource();
    activeCompactionAbort = abort;
    // gh-1430 E3: no agent events fire during compaction, so the
    // liveness watches would stay blind over a multi-minute summarizer
    // request — arm the tier-2 reasoning line for the window (line
    // mode/headless; the TUI busy row owns that surface).
    waiting.compactionLivenessStart();
    final runToken = agent.cancelToken;
    if (runToken != null) {
      unawaited(
        runToken.onCancel.then((_) => abort.cancel(runToken.cancelReason)),
      );
    }
    try {
      return await _runAutoCompactWithToken(
        label,
        abort.token,
        session: session,
        force: force,
        softTriggered: softTriggered,
        mergedHandOver: mergedHandOver,
        attemptBudgetOverride: attemptBudgetOverride,
      );
    } finally {
      activeCompactionAbort = null;
      waiting.compactionLivenessEnd();
      // Issue #1085 round-1 (review 🚨): a cancelled compaction must
      // surface as an ABORT, not as a failed pass. Both engines convert
      // the cancelled summarizer into `ok: false` (the classic `_attempt`
      // catch-all, and the structured judge's `on Object` fallback, which
      // then fires a SECOND provider call after the abort), so the
      // funnel's `on CancelledException` could never fire off the return
      // value alone and the loop relaunched compaction the user just
      // stopped.
      abort.token.throwIfCancelled();
    }
  }

  /// One compaction run's outcome for callers that distinguish a real
  /// pass from a quiet no-op: [reportedPass] = a pass rendered its
  /// report; [donePasses] = the passes [AutoCompactorHooks.onDone] closed
  /// the bracket with (0 = the engine folded nothing — under-trigger or
  /// gate-declined; ≥ 1 without a report = local-trim-only or a failed
  /// ladder).
  Future<ReportedPassDonePasses> _runAutoCompactWithToken(
    String label,
    CancelToken token, {
    Session? session,
    bool force = false,
    bool softTriggered = false,
    bool mergedHandOver = true,
    Duration? attemptBudgetOverride,
  }) async {
    final smol = config.modelRolesResolver?.resolveRole(smolModelRole);
    final hooks = _AutoCompactorCliHooks(
      this,
      auto: label == '[auto-compacted]',
      exitRun: label == '[compacted-on-exit]',
    );
    await AutoCompactorFactory(
      // `this.session` — the CLI's live session field; the bare name is
      // the nullable parameter here (pre-partless `session ?? _session!`).
      session: session ?? this.session!,
      state: agent.state,
      window: cliEffectiveContextWindow,
      settings: effectiveCompactionSettings,
      sources: AutoCompactorSources(
        smolStream: smol?.stream,
        smolModel: smol?.model,
        mainStream: streamFunction,
        mainModel: agent.state.model,
      ),
      hooks: hooks,
      prompts: CompactionPrompts.fromOverrides(config.promptOverrides),
      // Issue #287: structured is the default fallback; an explicit
      // config choice (config.compactionEngine) or a live override from
      // the settings flow (config.liveCompactionEngine, #288) still wins.
      engine: _activeCompactionEngine,
      // Judge budget knob (issue #541): null keeps the 300s default
      // (gh-740 M1: raised from 90s — a 262k-token checkpoint on a slow
      // provider could not be summarized within 90s, bricking sessions).
      // gh-2892: the best-effort exit pass passes the SMALLER dedicated
      // exit budget (min(judgeBudget, compactOnExitTimeoutSeconds)) — a
      // dead summarizer must never stall a finished run's exit; mid-run
      // callers pass nothing and keep the full budget.
      attemptBudget:
          attemptBudgetOverride ??
          Duration(seconds: config.compactionJudgeBudgetSeconds ?? 300),
      // gh-2892 AC4: the SAME override bounds the WHOLE run. The classic
      // engine defaults its total to attemptBudget × maxAttempts, and
      // the structured engine's whole-run watchdog defaults to 15 min —
      // neither would honor a 45s exit budget on its own (the structured
      // engine's per-call judge budget does not bound the checkpoint
      // summarize call). One bounded budget for the best-effort pass on
      // both engines: the first timed-out attempt collapses the ladder
      // and the finished run exits.
      totalBudget: attemptBudgetOverride ?? const Duration(minutes: 15),
      // gh-1409: the enabled skills' operative lines ride every
      // summarization prompt as the verbatim-preserve pinned block.
      operativeSkills: cliEnabledSkills,
      // Issue #1085 M1/M3: linked cancellation — see [runAutoCompact].
      runToken: token,
      // gh-1680 AC4: the learned per-model message cap rides every
      // compaction — `count ≥ cap − margin` fires even when the token
      // trigger is untouched (the pre-emptive trigger).
      messageCap: modelCaps.learnedCapFor(agent.state.model),
      // GOAL #2394 (AC1/AC2): the last main request as sent (S0) — a
      // snapshot valid for the session's model selects the merged
      // hand-over (cache-affine prefix); the budget knob is
      // `compaction.handOver.maxTokens` (null → the adapter's default).
      // gh-2895 (AC4): the compact-on-exit pass keeps the snapshot
      // wired too — with no distinct smol role the exit fold rides the
      // warm-cache merged hand-over (1 LLM call, ~100% cacheRead on S0)
      // instead of the standalone digest re-uploading the same history
      // uncached on the very same model; a distinct smol role still
      // selects `standalone` (mode table row 3).
      requestSnapshot: mergedHandOver
          ? agent.requestSnapshots.validFor(agent.state.model)
          : null,
      handOverMaxTokens: config.effectiveCompactionTuning?.handOverMaxTokens,
      // GOAL #2394 (AC11): the post-run soft line armed this run.
      softTriggered: softTriggered,
      // gh-2895 (E4): the USER-invoked labels (`/compact`, the exit
      // fold) may claim the nothing-foldable relief on a zero-pass
      // forced run below the trigger; the observation-forced channels
      // (`[auto-compacted]` — E1 pending, overflow relief, resume boot
      // cap) keep the gh-1742 classic belt.
      userForced: label == '[compacted]' || label == '[compacted-on-exit]',
      memoryExtractionHook: (text) async {
        final tui = tuiController;
        tui?.setBusyPhase('Extracting memory…');
        // Best-effort and BOUNDED: a wedged smol endpoint used to keep the
        // phase label up for the whole role-chain retry ladder (minutes
        // per pass — the "Extracting memory… 1025s" stall). Cancel the
        // extraction stream after the deadline, hard-cap the wait anyway,
        // and restore the compaction phase label either way. A timeout
        // skips extraction for this pass only — never the compaction.
        final source = CancelTokenSource();
        final deadline = Timer(
          AgentCli.memoryExtractionDeadline,
          source.cancel,
        );
        try {
          final hook = compactionMemoryHook(
            memory: memory,
            stream: smol?.stream ?? streamFunction,
            model: smol?.model ?? agent.state.model,
            cancelToken: source.token,
          );
          if (hook != null) {
            await hook(text).timeout(AgentCli.memoryExtractionHardCap);
          }
        } on TimeoutException {
          logDiagnostic(
            'memory extraction skipped: exceeded '
            '${AgentCli.memoryExtractionHardCap.inSeconds}s hard cap',
          );
        } finally {
          deadline.cancel();
          pushBusyPhase('Compacting context…');
        }
      },
      force: force || label == '[compacted]',
    ).run();
    // GOAL #2394 (D8): any run — success or failure alike — starts the
    // hysteresis window; a run that appended records moved the
    // projection the snapshot described, so S0 is stale.
    handOverTrigger.recordRun();
    // "May have appended", not "reported success": a hidden range can land
    // before a ladder kill (reportedPass stays false) and the run still
    // moved the projection the snapshot described.
    agent.invalidateRequestSnapshot('compaction run');
    persistedCount = agent.state.messages.length;
    return (reportedPass: hooks.reportedPass, donePasses: hooks.donePasses);
  }
}

/// Issue #387: emergency relief for the loop's over-window guard — an
/// extension so agent_cli.dart stays under the 2800-line size gate.
extension OverWindowGuardRelief on AgentCli {
  /// ONE synchronous compaction pass over the live transcript, run when
  /// the loop's guard is about to refuse an over-window request. Returns
  /// the relieved message list to retry with, or `null` when nothing
  /// hideable remains (or the pass failed to shrink anything) — the loop
  /// then surfaces its verbatim guard error. The loop re-measures the
  /// returned list on the same basis ([liveRequestTokens]), so a list
  /// that is still over the window is refused there too (E1 fail-fast,
  /// never a loop).
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<List<Message>?> relieveOverWindow(
    List<Message> overWindow, {
    Session? session,
  }) async {
    // `this.session` — the CLI's live session field; the bare name is the
    // nullable parameter (pre-partless `session ?? _session`). Without the
    // field fallback every request-path relief (which passes no session)
    // no-oped here and the guard error terminated the run.
    final target = session ?? this.session;
    if (target == null) return null;
    logDiagnostic(
      'over-window relief start sid=$logSid '
      'messages=${agent.state.messages.length}',
    );
    final beforeTokens = estimateRequestTokens(
      overWindow,
      systemPrompt: agent.state.systemPrompt,
      tools: agent.state.tools,
      calibration: agent.state.overheadCalibration,
    );
    // gh-209: the relief path runs ONLY the emergency tier —
    // deterministic, seconds, no LM call on any path. The quality tier
    // (judge/checkpoints) owns the turn boundaries (the post-run fold
    // and the pre-flight); a slow or unusable judge class can no longer
    // turn an in-turn overflow into a ≤15 min silent stall.
    // Scope-2 B (owner): a visible, ONE-time-per-session line before
    // the relief — before this, the run just stopped and compacted
    // with only the busy phase to show for it.
    if (guardStopNotice.shouldWarn(session?.cachedId)) {
      io.writeln(
        tuiWarning(
          'warning: context ${liveRequestTokens()}/$cliEffectiveContextWindow: '
          'request exceeded the window — auto-compacting',
        ),
      );
    }
    pushBusyPhase('Compacting context…');
    final EmergencyReliefOutcome reliefOutcome;
    try {
      reliefOutcome = await _runEmergencyRelief(session: target);
    } finally {
      pushBusyPhase('');
    }
    // gh-241 follow-up #5d (D6): what this relief really did — content
    // hidden or trimmed, or a figure that moved because its basis did.
    reliefCutContent =
        reliefOutcome.hiddenRecords > 0 || reliefOutcome.usedTrimValve;
    final relievedProjection = agent.state.messages.toList();
    // gh-241 follow-up #5 (F3/R5): the relief rebuilt the projection from
    // the session — a hidden range can leave it opening on an assistant
    // or tool fragment whose user turn is gone. The request never starts
    // there: cut at the first user turn, and log what was dropped.
    final after = cutAtUserTurnBoundary(
      relievedProjection,
      reason: 'over-window relief',
      onDropped: (leading, site) => logDiagnostic(
        '$site sid=$logSid — dropped $leading leading non-user '
        'message(s) so the request opens on a user turn',
      ),
    );
    final afterTokens = liveRequestTokens();
    if (afterTokens >= beforeTokens) {
      logDiagnostic('over-window relief no-op sid=$logSid');
      return null;
    }
    logDiagnostic(
      'over-window relief done sid=$logSid tokens≈$afterTokens '
      '(estimate; was ≈$beforeTokens, ${after.length} messages, '
      'hidden=${reliefOutcome.hiddenRecords}, '
      'trim=${reliefOutcome.usedTrimValve})',
    );
    // Issue #1085 M3: the relieved turn CONTINUES — say so visibly, the
    // post-compaction silence is exactly what this run must never do. A
    // reduce-but-still-over relief stays unmarked: the guard's verbatim
    // error is the honest next line there (the loop re-measures the
    // returned list on the window basis).
    if (afterTokens <= cliEffectiveContextWindow) {
      io.writeln(
        style.dim(
          '[resuming] continuing the turn on the relieved context (older '
          'content hidden or trimmed in memory — no summary pass ran)',
        ),
      );
    }
    return after;
  }

  /// The emergency tier over the live session (gh-209): deterministic
  /// hide (dedup reads, keep-N-recent per tool class) + the local trim
  /// valve. No LM call is attempted on ANY path. Every CLI compaction
  /// entry point awaits inline (there is no fire-and-forget compactor),
  /// so this cannot overlap the quality tier's post-run pass.
  Future<EmergencyReliefOutcome> _runEmergencyRelief({Session? session}) async {
    // `this.session` — the CLI's live session field; the bare name is the
    // nullable parameter (pre-partless `session ?? _session!`).
    final target = session ?? this.session!;
    final relief = EmergencyRelief(
      session: target,
      state: agent.state,
      window: cliEffectiveContextWindow,
      settings: effectiveCompactionSettings,
    );
    // The hide snapshot reads the SAME session the relief runs on: the
    // boot-cap relief passes an explicit session while `session` is
    // still unset (gh-241 × gh-2423 fusion — the snapshot rode `session!`
    // and crashed the boot-cap relief with a null check).
    final knownHiddenRanges = hiddenRangeIdsIn(await target.getEntries());
    final tokensBefore = liveRequestTokens();
    final outcome = await relief.run();
    // The relief re-anchored the live transcript from the session
    // projection (refreshAgentState) — keep the persist cursor in step,
    // exactly like the quality tier's post-run bookkeeping, and drop S0
    // (GOAL #2394 AC2): it described the pre-relief, over-window prefix.
    agent.invalidateRequestSnapshot('over-window relief');
    persistedCount = agent.state.messages.length;
    // GOAL #2394 (gh-2407 review thread 1): the relief replaced the
    // projection — the pre-relief S0 is stale (the post-run soft trigger
    // would otherwise build the merged hand-over over the over-window
    // prefix the relief just re-anchored away).
    agent.invalidateRequestSnapshot(
      'over-window relief replaced the '
      'projection',
    );
    // gh-2423 C3: the emergency tier's hide gets its honest numbers too
    // (the #2264 continuation notice names the event; this names N/X/Y/W).
    if (outcome.hiddenRecords > 0) {
      await emitPostHideNotice(
        knownHiddenRanges: knownHiddenRanges,
        tokensBefore: tokensBefore,
        tokensNow: liveRequestTokens(),
        persistAtLeaf: true,
      );
    }
    return outcome;
  }
}

/// gh-1680: the message-cap self-heal's host relief. The provider refused
/// the request because the message ARRAY exceeded its cap (not the
/// tokens), so the success criterion here is the MESSAGE COUNT, not the
/// token estimate ([relieveOverWindow]'s no-op test would misjudge a
/// token-healthy transcript). ONE synchronous compaction pass over the
/// live transcript; returns the relieved list for the loop's single
/// retry, or null when the count could not be reduced (nothing hideable —
/// the retry then rides the coalesced payload alone, and a second refusal
/// surfaces the terminal error).
extension AgentCliMessageCapRelief on AgentCli {
  /// The message-cap relief pass (gh-1680): folds the over-cap transcript
  /// through the summarizer so the loop can continue under the cap.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<List<Message>?> relieveMessageCap(List<Message> overCap) async {
    if (session == null) return null;
    logDiagnostic(
      'message-cap relief start sid=$logSid messages=${overCap.length}',
    );
    final beforeCount = overCap.length;
    // gh-209: the emergency tier ONLY — the trim valve owns the
    // message-count dimension (the hide passes fold groups into
    // markers, which keeps the count; the valve bounds it mechanically).
    pushBusyPhase('Compacting context…');
    final EmergencyReliefOutcome reliefOutcome;
    try {
      reliefOutcome = await _runEmergencyRelief();
    } finally {
      pushBusyPhase('');
    }
    final after = agent.state.messages.toList();
    if (after.length >= beforeCount) {
      logDiagnostic('message-cap relief no-op sid=$logSid');
      return null;
    }
    logDiagnostic(
      'message-cap relief done sid=$logSid messages=${after.length} '
      '(was $beforeCount, hidden=${reliefOutcome.hiddenRecords}, '
      'trim=${reliefOutcome.usedTrimValve})',
    );
    io.writeln(
      style.dim(
        '[message cap] context compacted before the retry — continuing '
        'the turn',
      ),
    );
    return after;
  }
}

/// Over-window continuation funnel (issue #1085 M2; moved from
/// agent_cli.dart under the repo's 2800-line size gate). Same library, so
/// private state is in scope.
///
/// The bounded-retry budget: the old single shot died quietly whenever one
/// compaction pass freed less than the whole window.
const int _overWindowContinueAttempts = 2;

/// Delivered to the model when the over-window guard stopped a run and
/// the post-run compaction freed the window: names what happened and
/// how to avoid re-filling the context.
const String _overWindowContinuationNotice =
    '<system-notice>\n'
    'The previous run was stopped by the context-window guard: the '
    'outgoing request exceeded the model window and was NOT sent. The '
    'transcript was auto-compacted just now (most of it is preserved as '
    'a summary; the session file keeps the full history). Continue the '
    'interrupted task from where it stopped. Avoid re-reading whatever '
    'filled the window (huge tool outputs, whole files) — use targeted '
    'reads (offset/limit or :A-B selectors) instead.\n'
    '</system-notice>';

/// Delivered to the model when a probable-overflow stop (gh-2470) armed
/// the same funnel: the provider REFUSED the request — the guard did not —
/// so the notice names the refusal honestly while prescribing the same
/// relief.
const String _probableOverflowContinuationNotice =
    '<system-notice>\n'
    'The previous run was stopped by a probable context overflow: the '
    'provider refused this exact history repeatedly with the same error, '
    'so the history itself was judged poisonous. The transcript was '
    'auto-compacted just now (most of it is preserved as a summary; the '
    'session file keeps the full history). Continue the interrupted task '
    'from where it stopped. Avoid re-reading whatever filled the context '
    '(huge tool outputs, whole files) — use targeted reads (offset/limit '
    'or :A-B selectors) instead.\n'
    '</system-notice>';

/// One post-compaction relief verdict (issue #2264): a PURE decision
/// over the POST-RUN measurements, table-pinned in
/// test/cli/agent_cli_over_window_continuation_retry_test.dart. The
/// stale PRE-RUN overCap gate does NOT participate — issue #2264
/// removed it from the criterion (a pass that relieved BOTH dimensions
/// used to fail on the stale flag, the funnel's second attempt no-oped,
/// and the gh-1914 valve plus its false "still ~N vs W" line fired on a
/// now-HEALTHY transcript). The count dimension is the CURRENT message
/// count vs the learned cap, re-read per attempt.
enum OverWindowReliefVerdict {
  /// Both dimensions relieved: the pass is a success — no second
  /// attempt, no trim, the interrupted task resumes.
  success,

  /// The transcript fits the window but the learned-cap count trigger
  /// still fires: the request is legal as-is — no valve, continue
  /// truthfully (never trim a healthy transcript).
  continueUnderWindow,

  /// Tokens still over the window after a pass ran: the mechanical trim
  /// valve applies with truthful numbers (its null outcome still ends
  /// in the loud exhausted verdict — runtime, not a decision here).
  trimValve,

  /// No compaction pass ran: the honest zero-pass exhausted verdict
  /// stands (a disabled or refused config).
  exhausted,
}

/// Pure: maps one post-run measurement set to its [OverWindowReliefVerdict].
/// `passesRan > 0` keeps the zero-pass honesty of a disabled/refused
/// config; `afterTokens == window` FITS (the criterion is `<=`).
OverWindowReliefVerdict overWindowReliefVerdict({
  required int afterTokens,
  required int window,
  required bool messageCapTriggered,
  required int passesRan,
}) {
  if (passesRan <= 0) return OverWindowReliefVerdict.exhausted;
  if (afterTokens > window) return OverWindowReliefVerdict.trimValve;
  return messageCapTriggered
      ? OverWindowReliefVerdict.continueUnderWindow
      : OverWindowReliefVerdict.success;
}

/// The compaction-pass plural for the funnel receipts.
String compactionPassesLabel(int passesRan) =>
    passesRan == 1 ? 'pass' : 'passes';

/// How a context-window stop settled (gh-241 follow-up #5e, E2).
enum ContextStopOutcome { compacting, ended, failed }

extension OverWindowContinuation on AgentCli {
  /// The continuation prompt for an over-window resume, naming what the
  /// compaction hid — record kinds + turn spans — and how to recover it
  /// via `compact_expand` (issue #438 AC4). Nothing hidden (classic
  /// compaction) keeps the fixed notice.
  Future<String> _overWindowContinuationPrompt() async {
    final session = this.session;
    final recoverables = session == null
        ? ''
        : hiddenRecoverablesSummary(
            // gh-2759 rework: the SAME branch-complete basis the context
            // markers were rendered with — the notice names compact_expand
            // spans, so it must not number the resident window while the
            // markers number the full branch.
            (await session.buildTranscriptProjection()).index,
          );
    // The notice CLASS follows the stop that armed the funnel
    // ([contextStopIsProbableOverflow]): the guard's "request was NOT
    // sent" story would be false for a probable-overflow refusal, which
    // the provider DID see.
    final base = contextStopIsProbableOverflow
        ? _probableOverflowContinuationNotice
        : _overWindowContinuationNotice;
    contextStopIsProbableOverflow = false;
    if (recoverables.isEmpty) return base;
    return base.replaceFirst(
      '</system-notice>',
      '$recoverables\n</system-notice>',
    );
  }

  /// Whether the over-window continuation WILL run for [message]: the
  /// guards of [maybeOverWindowContinue], shared so the forensics log
  /// and the settlement can never disagree (gh-241 follow-up #5e, E2).
  /// gh-2470: the probable-overflow class arms the funnel too — a
  /// deterministic per-history provider refusal gets the same
  /// persist → auto-compact → continue relief, so a following «continue»
  /// never re-sends the byte-identical poisonous history without a
  /// relief attempt.
  /// Internal: shared across the agent_cli facade files.
  @internal
  bool contextStopContinuationArmed(
    AssistantMessage lastMessage, {
    required bool isAutoContinue,
  }) =>
      !isAutoContinue &&
      !overWindowAutoResumed &&
      (isContextWindowExhaustedError(lastMessage.errorMessage) ||
          isProbableOverflowError(lastMessage.errorMessage));

  /// Settles the stashed context-stop turn end (gh-241 follow-up #5e,
  /// E2). `compacting`: `stop=compacting (continuation pending)` and NO
  /// `run end` (the continuation's own run logs it). `ended` /
  /// `failed`: the honest `stop=error` plus `run end`. One line per
  /// stop; a second call for the same stop is a no-op.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void settleContextStopLog(ContextStopOutcome outcome) {
    final pending = pendingContextStop;
    if (pending == null) return;
    switch (outcome) {
      case ContextStopOutcome.compacting:
        pendingContextStop = null;
        logDiagnostic(
          'turn end sid=$logSid stop=compacting (continuation pending)',
        );
      case ContextStopOutcome.ended:
        pendingContextStop = null;
        logDiagnostic('turn end sid=$logSid stop=${pending.stopReason.name}');
        logDiagnostic('run end sid=$logSid');
      case ContextStopOutcome.failed:
        // `compacting` was already logged for this stop: the continuation
        // ran but did not complete the turn — the run ends here, once.
        pendingContextStop = null;
        logDiagnostic(
          'turn end sid=$logSid stop=error (the continuation did not '
          'complete)',
        );
        logDiagnostic('run end sid=$logSid');
    }
  }

  /// Over-window auto-continuation: on a context-window-exhausted stop,
  /// persist, auto-compact and — when the window was actually freed —
  /// resume the interrupted task on its own (ending the run there left
  /// live agents idle mid-task, a harness hang). `true` = turn consumed.
  ///
  /// Issue #1085 M2: the old single shot died quietly. Now the compaction
  /// is retried in a bounded loop (success = the transcript FITS the
  /// window, not "any reduction") and exhaustion ends the task with a
  /// LOUD terminal error naming the exit reason — calm yellow notes are
  /// for recoverable states, not task abandonment.
  /// Internal: shared across the agent_cli facade files.
  @internal
  Future<bool> maybeOverWindowContinue(
    AssistantMessage lastMessage, {
    required bool isAutoContinue,
  }) async {
    if (!contextStopContinuationArmed(
      lastMessage,
      isAutoContinue: isAutoContinue,
    )) {
      return false;
    }
    // gh-2470: the notice class follows the stop — a probable-overflow
    // refusal tells the model the provider refused the history, not that
    // the guard stopped an unsent request.
    contextStopIsProbableOverflow =
        isProbableOverflowError(lastMessage.errorMessage) &&
        !isContextWindowExhaustedError(lastMessage.errorMessage);
    overWindowAutoResumed = true;
    await ttsr?.settled;
    await persistMessages();
    final run = await _runOverWindowContinueAttempts();
    if (run.continued) return true;
    _throwIfUserAborted();
    return _settleUncontinuedOverflow(run.passesRan, run.lastFailure);
  }

  /// The bounded continuation attempts after a context-window stop
  /// (issue #1085): each attempt runs the under-window paths and then
  /// the forced pass ([_overWindowContinueOnce]); a user abort stays an
  /// abort, any other failure is recorded and the next attempt runs.
  Future<ContinuedPassesRanLastFailure> _runOverWindowContinueAttempts() async {
    final passesBefore = compactionPassesStarted;
    String? lastFailure;
    for (var attempt = 1; attempt <= _overWindowContinueAttempts; attempt++) {
      // The user's explicit stop wins over any retry (issue #1085
      // round-1, review 🚨): the engines report a cancelled compaction as
      // a failed pass, so without this gate the loop would relaunch a
      // fresh compaction after Ctrl+C and even resume the stopped task.
      _throwIfUserAborted();
      try {
        if (await _overWindowContinueOnce()) {
          return (
            continued: true,
            passesRan: compactionPassesStarted - passesBefore,
            lastFailure: lastFailure,
          );
        }
      } on CancelledException {
        // A user abort (Ctrl+C, issue #1085) must stay an abort: no
        // retry, no loud-continue error — it propagates to
        // [handleRunError] like any cancelled run. Reached via the
        // [runAutoCompact] rethrow of a cancelled token; the belt above
        // covers the aborts that land between attempts.
        rethrow;
      } on Object catch (error) {
        lastFailure = '$error';
        logDiagnostic(
          'over-window compaction attempt $attempt failed '
          'sid=$logSid: $error',
        );
      }
    }
    return (
      continued: false,
      passesRan: compactionPassesStarted - passesBefore,
      lastFailure: lastFailure,
    );
  }

  /// One attempt: the under-window paths first (the regime's hide-only
  /// relief, the unforced pass), then the `auto-compacting…` pass FORCED
  /// (gh-241 follow-up #5d, D5). `true` = the interrupted task was handed
  /// a continuation.
  Future<bool> _overWindowContinueOnce() async {
    // The under-window paths first, as before: the regime's hide-only
    // relief (it reports its own line) or the unforced pass — success
    // retries the interrupted task.
    if (await maybeAutoCompact()) {
      await _resumeAfterOverflowPass();
      return true;
    }
    // gh-241 follow-up #5d (D5 — owner live test round 5): the LM
    // pass the note promises ("auto-compacting…") runs FORCED once
    // the above yielded nothing. In the owner's run the hide-only
    // relief had nothing left to cut, `maybeAutoCompact` stood
    // down, and the read-only turn ended in `stop=error` with
    // "auto-compacting…" on screen and ZERO passes run.
    // Forced — but never over a disabled engine (zero passes stay
    // honest; the funnel itself does not read `enabled`, only
    // [shouldCompact] does), and never through an ARMED one-shot
    // E1 pass (gh-2259 AC2): that pass belongs to the next
    // pre-flight, which consumes it with `force: true`.
    final model = agent.state.model;
    final e1Armed = modelCaps.isPremptivePassPending(model.provider, model.id);
    if (effectiveCompactionSettings.enabled &&
        await runAutoCompact(
          '[auto-compacted]',
          force: !e1Armed,
        ).then((r) => r.reportedPass)) {
      await _resumeAfterOverflowPass();
      return true;
    }
    return false;
  }

  /// Hands the interrupted task its continuation after a pass ran. Abort
  /// gate between a successful funnel compaction and the resumed run
  /// (issue #1085 round-2 review): the fresh prompt below RESETS the
  /// sticky flag, so the belt alone cannot see an abort that lands in
  /// this window.
  Future<void> _resumeAfterOverflowPass() async {
    _throwIfUserAborted();
    io.writeln(
      tuiWarning('[context overflowed — auto-compacted; continuing the turn]'),
    );
    io.writeln(style.dim('[resuming] continuing the interrupted task'));
    await _runContinuationPromptSafe();
  }

  /// No attempt continued the task: the shared pure verdict (issue #2264)
  /// decides between the mechanical local trim valve (issue #1914), the
  /// honest exhausted verdict and a transcript that already fits.
  Future<bool> _settleUncontinuedOverflow(
    int passesRan,
    String? lastFailure,
  ) async {
    // Issue #1914 graceful recovery: after the bounded LM passes failed to
    // free the window, do NOT kill the task — apply the mechanical local
    // trim valve (the same endpoint-free path the resume boot cap uses, gh-
    // 1425) so the run continues on a trimmed context. The session file
    // keeps every record; the next turn's pre-flight retries the LM path.
    // Only when nothing is droppable (or compaction never ran — a disabled
    // config keeps its honest zero-pass verdict) does the loud terminal
    // verdict stand.
    // Issue #2264: the decision rides the shared pure verdict, measured
    // POST-RUN — never trim a HEALTHY transcript: under the window the
    // request is legal as-is (no valve, no false "still ~N vs W" claim).
    final verdict = overWindowReliefVerdict(
      afterTokens: liveRequestTokens(),
      window: cliEffectiveContextWindow,
      messageCapTriggered: messageCapTriggerReached(
        agent.state.messages.length,
        modelCaps.learnedCapFor(agent.state.model),
      ),
      passesRan: passesRan,
    );
    if (verdict == OverWindowReliefVerdict.trimValve) {
      final tokens = liveRequestTokens();
      final trimmed = localTrimValve(
        messages: agent.state.messages,
        reason:
            '2 compaction passes did not free the $cliEffectiveContextWindow-'
            'token window',
        window: cliEffectiveContextWindow,
        settings: effectiveCompactionSettings,
        overheadTokens: _liveOverheadTokens(),
      );
      if (trimmed != null) {
        agent.state.messages = trimmed.messages;
        persistedCount = agent.state.messages.length;
        final after = liveRequestTokens();
        logDiagnostic(
          'over-window continuation local-trim sid=$logSid tokens≈$tokens '
          '-> ≈$after (estimate; dropped ${trimmed.dropped})',
        );
        io.writeln(
          style.dim(
            '[context trimmed] still ~$tokens tokens vs the '
            '$cliEffectiveContextWindow-token window after $passesRan '
            'compaction ${compactionPassesLabel(passesRan)} — trimmed '
            'locally to ~$after tokens; the full history stays in the '
            'session file',
          ),
        );
        await _runContinuationPromptSafe();
        return true;
      }
      // The valve found nothing droppable: the loud exhausted verdict
      // below.
    } else if (verdict == OverWindowReliefVerdict.exhausted) {
      // The honest zero-pass verdict (a disabled/refused config) stands.
    } else {
      // success / continueUnderWindow: the transcript FITS the window —
      // the request is legal as-is. No valve, no trim, no false
      // "still ~N vs W" claim: continue the interrupted task on the
      // transcript that fits.
      final tokens = liveRequestTokens();
      io.writeln(
        style.dim(
          '[context fits] ~$tokens tokens vs the '
          '$cliEffectiveContextWindow-token window after $passesRan '
          'compaction ${compactionPassesLabel(passesRan)} — continuing '
          'the interrupted task',
        ),
      );
      await _runContinuationPromptSafe();
      return true;
    }
    await _reportContinuationExhausted(passesRan, lastFailure);
    return true;
  }

  /// The funnel's abort gate (issue #1085 round-1): an explicit user stop
  /// surfaces as [CancelledException] — no retry, no false "exhausted"
  /// verdict, no resumed task.
  void _throwIfUserAborted() {
    if (runAbortRequested) {
      throw CancelledException('interrupted by user');
    }
  }

  /// The resumed prompt run with its failure armor: ANY failure inside the
  /// continuation machinery (the recoverables scan over the resident set,
  /// the notice build, the resumed prompt's pre-flight) surfaces as a
  /// NAMED error and leaves the session resumable — never a bare "Null
  /// check operator used on a null value" line killing the turn
  /// (issue #673 AC4).
  Future<void> _runContinuationPromptSafe() async {
    try {
      final prompt = await _overWindowContinuationPrompt();
      await runPrompt(prompt, isAutoContinue: true);
    } on Object catch (error) {
      logDiagnostic('over-window continuation failed sid=$logSid: $error');
      io.writeln(tuiError('error: compaction continuation failed: $error'));
    }
  }

  /// The bounded-retry exhaustion path (issue #1085 M2c): persist the
  /// compacted transcript so nothing rides on the dead turn, then end the
  /// task with the real exit reason — never silence. The verdict names
  /// what actually happened: how many compaction passes ran (zero is
  /// possible — compaction disabled or refused), the last failure, and
  /// the honest token/window numbers.
  Future<void> _reportContinuationExhausted(
    int passesRan,
    String? lastFailure,
  ) async {
    final tokens = liveRequestTokens();
    // Same ordering as [afterRun]: let an in-flight TTSR abort/inject/
    // retry chain finish before the panels report completion.
    await ttsr?.settled;
    await persistMessages();
    // The turn is consumed with no inner run, so the normal finish path
    // ([afterRun]) never runs — its hub-panel bookkeeping must not be
    // skipped (issue #1085 round-1), while its post-run compaction must
    // (the transcript is still over the window; another automatic pass
    // would fight the verdict just printed).
    hubCompletePanels();
    logDiagnostic(
      'over-window continuation exhausted sid=$logSid '
      'passes=$passesRan tokens=$tokens '
      'window=$cliEffectiveContextWindow failure=$lastFailure',
    );
    final attemptsNote = passesRan == 0
        ? 'compaction did not run (disabled or nothing to summarize)'
        : '$passesRan compaction ${passesRan == 1 ? 'pass' : 'passes'} '
              'did not free it';
    final cause = lastFailure == null ? '' : ' Last failure: $lastFailure.';
    io.writeln(
      tuiError(
        'error: the transcript is still ~$tokens tokens vs a '
        '$cliEffectiveContextWindow-token window — $attemptsNote. '
        'The task was NOT continued.$cause Run /compact (or start a '
        'fresh session with /new), then repeat your message.',
      ),
    );
  }

  /// Whether an empty assistant reply should get the one-shot "continue"
  /// nudge: clean stop, nothing actionable, nudge budget left.
  ///
  /// Issue #1085 M2b: auto-continued runs get the nudge LIKE ANY RUN —
  /// the old `!isAutoContinue` exclusion left a degenerate continuation
  /// idle forever (silent after the compaction, again). The budget is
  /// per logical turn (reset at every real user prompt, [beginUserPrompt];
  /// auto-continues skip that reset on purpose), so the nudged run itself
  /// cannot re-nudge: empty → nudge → empty settles instead of looping
  /// forever.
  ///
  /// gh-1577: the verdict comes from the shared empty-completion
  /// classifier. Only a CLEAN empty is nudgeable — an empty that follows
  /// partial content is the loop's bounded-retry hiccup (the loop either
  /// recovers it or converts exhaustion into a run error before it reaches
  /// here), and aborted/errored streams keep their own terminal paths.
  /// Internal: shared across the agent_cli facade files.
  @internal
  bool shouldContinueAfterEmptyReply(Message? lastMessage) {
    if (emptyReplyNudgesLeft <= 0) return false;
    if (lastMessage is! AssistantMessage) return false;
    return classifyEmptyCompletion(agent.state.messages, lastMessage) ==
        EmptyCompletionVerdict.cleanEmpty;
  }
}

/// One automatic pass's trigger decision (see
/// [`_autoCompactTrigger`]): whether the hard or the soft line fired and
/// whether the one-shot E1 pass is the trigger (it must run forced).
final class _AutoCompactTrigger {
  const _AutoCompactTrigger({
    required this.hard,
    required this.soft,
    required this.e1PassPending,
  });

  final bool hard;
  final bool soft;
  final bool e1PassPending;
}
