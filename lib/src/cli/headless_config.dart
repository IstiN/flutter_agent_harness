/// The headless run-lifecycle config and drain policy (gh-1459).
///
/// `fa -p` (headless print mode) must not exit while background jobs it
/// was told to await are still running: after the final answer the run
/// drains live subagent AND background shell jobs — wait for the settles,
/// let the settle notices steer fresh reaction turns, and loop until
/// nothing is active — under ONE wall-clock ceiling
/// (`headless: shellJobDrainMs`, default 30 minutes). Past the ceiling the
/// pre-gh-1459 detach-with-summary applies: an infinite watch-loop job
/// must never hang headless forever. While the drain waits, an interim
/// liveness notice (gh-1459 ask #4 — `headless: shellJobQuietMs`, default
/// 5 minutes; elapsed + log tail + the bash_job escape hatch) keeps the
/// model able to wait, inspect, or kill instead of blocking blindly to
/// the ceiling.
library;

import 'dart:math';

import '../agent/message_cap.dart';
import '../exceptions.dart';

/// Default wall-clock ceiling for the headless background-job drain
/// (`headless: shellJobDrainMs`, gh-1459): 30 minutes.
const defaultShellJobDrainMs = 30 * 60 * 1000;

/// Default liveness-steer cadence for the headless drain
/// (`headless: shellJobQuietMs`, gh-1459 ask #4): every 5 minutes of a
/// still-running awaited shell job, ONE compact system-notice is steered
/// into a fresh turn (elapsed + log tail + the bash_job escape hatch) so
/// the model can keep waiting, inspect, or kill — never a passive block
/// to the ceiling. `0` disables the steers.
const defaultShellJobQuietMs = 5 * 60 * 1000;

/// The message floor of the end-of-run compaction (gh-2507): the live
/// transcript must carry MORE than this many messages for the exit pass
/// to fire — a trivial probe session has no cold-start worth buying.
const int compactOnExitMinMessages = 16;

/// The token floor of the end-of-run compaction (gh-2507): the live
/// transcript must estimate MORE than this many tokens (transcript
/// content only — the request overhead is not history) for the exit pass
/// to fire. The net-win line: below it the smol summarization call costs
/// about as much as the cold-start it saves.
const int compactOnExitMinTokens = 4096;

/// The window-aware net-win floor of the end-of-run compaction
/// (gh-2892): the effective token floor is
/// `max(compactOnExitMinTokens, round(window × ratio))` — folding at
/// exit spends 40s–180s of uncached summarization to shrink a session
/// that already fits in `< 20%` of the next leg's prompt-cached window,
/// where resuming the raw prefix via cacheRead is strictly faster and
/// cheaper. `0.0` restores the legacy flat 4096-token floor.
const double defaultCompactOnExitMinWindowRatio = 0.20;

/// The dedicated exit-pass budget in seconds (gh-2892 AC4): exit
/// compaction is explicitly best-effort — a dead summarizer must never
/// flip a finished run's verdict — so the pass runs under
/// `min(judgeBudget, this)` instead of borrowing the mid-run 300s
/// (`compactionJudgeBudgetSeconds`, gh-740 M1) that exists because
/// failing mid-run bricks a maxed-out session.
const int defaultCompactOnExitTimeoutSeconds = 45;

/// Whether the end-of-run headless compaction (gh-2507) fires for a
/// session whose raw history is [messageCount] messages ≈
/// [estimatedTokens] transcript tokens. [tokenFloor] is the effective
/// token bound (gh-2892: the caller passes
/// `max(compactOnExitMinTokens, round(window × minWindowRatio))`;
/// the default keeps the legacy flat floor). [messageDimension] keeps
/// the legacy `> compactOnExitMinMessages` OR-dimension alive — gh-2507
/// byte-identical when true; the window-ratio gate passes false (gh-2892
/// review round 2: the floor is token-only where a ratio actually
/// scales it, or a real review leg's 40+ mostly-small messages would
/// clear any ratio floor on message count alone). A session AT a floor
/// is not over it. Pure — unit-tested directly.
bool compactOnExitFloorReached({
  required int messageCount,
  required int estimatedTokens,
  int tokenFloor = compactOnExitMinTokens,
  bool messageDimension = true,
}) =>
    (messageDimension && messageCount > compactOnExitMinMessages) ||
    estimatedTokens > tokenFloor;

/// Whether the live [messageCount] is near a learned provider
/// message-cap (gh-1680): the pre-emptive trigger
/// `count ≥ cap − margin` — the one situation where a low token ratio
/// must still fold at exit, because the next leg would hit the provider's
/// hard message ceiling regardless of how few tokens it carries.
bool compactOnExitNearMessageCap(
  int messageCount,
  int? learnedCap, {
  int margin = kMessageCapDefaultMargin,
}) => messageCapTriggerReached(messageCount, learnedCap, margin: margin);

/// The effective token floor for the exit pass (gh-2892):
/// `max(compactOnExitMinTokens, round([window] × [minWindowRatio]))`.
/// A null/non-positive window (unknown model window) degrades to the
/// flat floor — no division by zero, no NaN (E4).
int compactOnExitTokenFloor(int? window, double minWindowRatio) {
  if (window == null || window <= 0) return compactOnExitMinTokens;
  return max(compactOnExitMinTokens, (window * minWindowRatio).round());
}

/// Why the end-of-run headless compaction (gh-2507) must NOT run for a
/// session in this state, or `null` when the pass may fire. The gates in
/// order: no session, the kill switch, the session-reuse intent
/// (gh-2892: an unnamed one-shot `fa -p` run — nobody will ever resume
/// the throwaway default session by name — skips unless the switch was
/// explicitly forced on), the compaction engine's own enablement, a
/// requested abort (a deliberate shutdown never spawns a fresh pass —
/// issue #1085 rule), an empty transcript, the floor (gh-2892: the
/// window-aware net-win line — below
/// `max(compactOnExitMinTokens, window × minWindowRatio)` the fold buys
/// nothing; a learned message-cap proximity folds anyway). The counts
/// are the FOLDABLE history — everything before the newest real user
/// turn (the original assignment never folds), passed by the CLI — so a
/// lone huge prompt clears no floor. Pure — unit-tested directly; the
/// CLI maps a non-null reason onto its dim skip diagnostic (the fa.log
/// line the A/B measurement reads).
String? compactOnExitSkipReason({
  required bool hasSession,
  required bool compactOnExit,
  required bool compactionEnabled,
  required bool abortRequested,
  required int messageCount,
  required int estimatedTokens,
  bool explicitSessionTarget = true,
  bool compactOnExitAlways = false,
  int? contextWindowTokens,
  double minWindowRatio = defaultCompactOnExitMinWindowRatio,
  int? learnedMessageCap,
  int learnedMessageCapMargin = kMessageCapDefaultMargin,
}) {
  if (!hasSession) return 'no session';
  if (!compactOnExit) return 'headless.compactOnExit: false (kill switch)';
  if (!explicitSessionTarget && !compactOnExitAlways) {
    return 'ephemeral print run (no --session/--resume)';
  }
  if (!compactionEnabled) return 'compaction disabled';
  if (abortRequested) return 'run abort requested';
  if (messageCount == 0) return 'empty transcript';
  if (compactOnExitNearMessageCap(
    messageCount,
    learnedMessageCap,
    margin: learnedMessageCapMargin,
  )) {
    return null;
  }
  return _belowFloorSkipReason(
    messageCount: messageCount,
    estimatedTokens: estimatedTokens,
    contextWindowTokens: contextWindowTokens,
    minWindowRatio: minWindowRatio,
  );
}

/// The token-side skip wording (gh-2892): null when the floor is met;
/// otherwise the skip reason. Split out of [compactOnExitSkipReason]
/// for the CRAP ratchet — the merged gate counted 13 decisions on the
/// combined body (13.00 > 12.0 at 100% coverage); each half stays
/// single-digit. Pure, byte-identical wording.
String? _belowFloorSkipReason({
  required int messageCount,
  required int estimatedTokens,
  required int? contextWindowTokens,
  required double minWindowRatio,
}) {
  // The window-ratio gate is token-only (gh-2892 review round 2): the
  // legacy gh-2507 message dimension (> 16 foldable messages) survives
  // only where no ratio scaling is in play — the ratio-0.0 restore and
  // the unknown window — where the flat floor's byte-identical OR
  // semantics stand. A real review leg (20–30 sequential tool calls ≈
  // 40–60 foldable messages) must not clear the floor on message count
  // alone at 19% of a 700k window — that is the stall AC2 kills.
  final messageDimension =
      minWindowRatio <= 0 ||
      contextWindowTokens == null ||
      contextWindowTokens <= 0;
  if (compactOnExitFloorReached(
    messageCount: messageCount,
    estimatedTokens: estimatedTokens,
    tokenFloor: compactOnExitTokenFloor(contextWindowTokens, minWindowRatio),
    messageDimension: messageDimension,
  )) {
    return null;
  }
  // The message dimension fired neither — this is the token side.
  // When the ratio actually raised the effective floor over the flat
  // one, the skip is the ratio gate's own and names the fill the A/B
  // measurement reads; with ratio 0.0 (or no known window) the legacy
  // flat-floor wording stands byte-identically.
  final window = contextWindowTokens;
  final ratioFloor = (window != null && window > 0)
      ? (window * minWindowRatio).round()
      : compactOnExitMinTokens;
  if (ratioFloor > compactOnExitMinTokens) {
    final fillPct = ((estimatedTokens * 100) / window!).round();
    final ratioPct = (minWindowRatio * 100).round();
    return 'below window ratio floor ($fillPct% < $ratioPct%)';
  }
  return 'below the floor';
}

/// The `headless:` yaml section (gh-1459): knobs of the headless
/// (`fa -p`) run lifecycle. Parsed strictly like `waiting:`/`jobs:` — a
/// bad schema throws at boot; negative values are rejected.
final class HeadlessConfig {
  const HeadlessConfig({
    this.shellJobDrainMs = defaultShellJobDrainMs,
    this.shellJobQuietMs = defaultShellJobQuietMs,
    this.compactOnExit = true,
    this.compactOnExitMinWindowRatio = defaultCompactOnExitMinWindowRatio,
    this.compactOnExitTimeoutSeconds = defaultCompactOnExitTimeoutSeconds,
    this.compactOnExitAlways = false,
  });

  /// How long a headless run may keep draining live background jobs
  /// (subagents + shell jobs) after the final answer before it detaches
  /// with the waiting summary (gh-1459). `0` is the shell-job kill
  /// switch: live shell jobs detach immediately (the pre-gh-1459 shell
  /// behavior), while the pre-existing subagent drain stays
  /// unconditional — a subagent-only wait is never cut short by `0`.
  final int shellJobDrainMs;

  /// The interim liveness cadence of the drain (gh-1459 ask #4): every
  /// `shellJobQuietMs` of a still-running awaited shell job, one compact
  /// system-notice is steered into a fresh turn. `0` disables the steers
  /// (the drain still waits, silently, to the ceiling).
  final int shellJobQuietMs;

  /// The end-of-run compaction kill switch (gh-2507): `false` opts every
  /// headless run out of the exit pass that folds the run's raw history
  /// into a checkpoint before the session seals — the A/B knob for the
  /// raw-history-resume (with provider cache) vs compacted-resume
  /// measurement. Default on.
  final bool compactOnExit;

  /// The window-aware net-win floor (gh-2892): the exit pass fires only
  /// when the foldable transcript estimates over
  /// `max(compactOnExitMinTokens, round(window × this))` tokens — below
  /// that the fold spends more uncached summarization latency than the
  /// next leg's cached raw-resume costs. `0.0` restores the legacy flat
  /// 4096-token floor. Parsed strictly: a number in `[0.0, 1.0]`.
  final double compactOnExitMinWindowRatio;

  /// The dedicated exit-pass budget in seconds (gh-2892 AC4): the exit
  /// summarization runs under
  /// `min(compactionJudgeBudgetSeconds, this)` — best-effort by
  /// contract, so a slow provider can never stall process exit for
  /// minutes after the verdict. Never affects the mid-run budget.
  /// Parsed strictly: an integer `>= 1`.
  final int compactOnExitTimeoutSeconds;

  /// Whether the exit-compaction switch was explicitly FORCED on at boot
  /// (gh-2892: the `--compact-on-exit` flag or a truthy
  /// `FA_COMPACT_ON_EXIT`) — the `'always'` mode that compacts even
  /// unnamed one-shot print runs. The YAML `headless.compactOnExit: true`
  /// (and the default) stay `'named-only'`: a config file merely carrying
  /// the default must not defeat the ephemeral-run gate.
  final bool compactOnExitAlways;

  /// gh-2892 AC1: the boot-time precedence merge — a copy of this config
  /// whose exit-compaction switch honors the CLI flag and the
  /// `FA_COMPACT_ON_EXIT` env twin ahead of the YAML value. The
  /// malformed-env check runs FIRST (a bad value fails fast naming the
  /// var even when a flag would have overridden it); a copy is returned
  /// only when the CLI/env surface actually carries intent (the identity
  /// otherwise — no copy churn on the plain-boot path).
  HeadlessConfig withCompactOnExitPrecedence({
    bool? flag,
    Map<String, String> env = const {},
  }) {
    final fromEnv = compactOnExitFromEnv(env);
    if (flag == null && fromEnv == null) return this;
    return HeadlessConfig(
      shellJobDrainMs: shellJobDrainMs,
      shellJobQuietMs: shellJobQuietMs,
      compactOnExit: resolveCompactOnExit(
        flag: flag,
        env: fromEnv,
        config: compactOnExit,
      ),
      compactOnExitMinWindowRatio: compactOnExitMinWindowRatio,
      compactOnExitTimeoutSeconds: compactOnExitTimeoutSeconds,
      compactOnExitAlways: flag == true || fromEnv == true,
    );
  }

  factory HeadlessConfig.fromYaml(Object? node) {
    if (node == null) return const HeadlessConfig();
    if (node is! Map) {
      throw ConfigException('headless must be a map, got: $node');
    }
    for (final key in node.keys) {
      if (!{
        'shellJobDrainMs',
        'shellJobQuietMs',
        'compactOnExit',
        'compactOnExitMinWindowRatio',
        'compactOnExitTimeoutSeconds',
        'compactOnExitAlways',
      }.contains('$key')) {
        throw ConfigException('unknown "headless" key: $key');
      }
    }
    final drainMs = _nonNegativeInt(node, 'shellJobDrainMs');
    final quietMs = _nonNegativeInt(node, 'shellJobQuietMs');
    final compactOnExit = node['compactOnExit'];
    if (compactOnExit != null && compactOnExit is! bool) {
      throw ConfigException('"headless.compactOnExit" must be a boolean');
    }
    final compactOnExitAlways = node['compactOnExitAlways'];
    if (compactOnExitAlways != null && compactOnExitAlways is! bool) {
      throw ConfigException('"headless.compactOnExitAlways" must be a boolean');
    }
    final minWindowRatio = _unitRatio(node, 'compactOnExitMinWindowRatio');
    final exitTimeout = _positiveInt(node, 'compactOnExitTimeoutSeconds');
    return HeadlessConfig(
      shellJobDrainMs: drainMs ?? defaultShellJobDrainMs,
      shellJobQuietMs: quietMs ?? defaultShellJobQuietMs,
      compactOnExit: compactOnExit is bool ? compactOnExit : true,
      compactOnExitMinWindowRatio:
          minWindowRatio ?? defaultCompactOnExitMinWindowRatio,
      compactOnExitTimeoutSeconds:
          exitTimeout ?? defaultCompactOnExitTimeoutSeconds,
      compactOnExitAlways: compactOnExitAlways is bool && compactOnExitAlways,
    );
  }

  static int? _nonNegativeInt(Map node, String key) {
    final value = node[key];
    if (value == null) return null;
    if (value is! int) {
      throw ConfigException('"headless.$key" must be an integer');
    }
    if (value < 0) {
      throw ConfigException('"headless.$key" must be >= 0 (0 disables it)');
    }
    return value;
  }

  /// A strictly-positive integer knob (gh-2892: the exit-pass budget —
  /// `0` is not "off", it is a nonsensical zero-second budget, so only
  /// `>= 1` parses; the pass itself is skipped by the gates, not by a
  /// zero here).
  static int? _positiveInt(Map node, String key) {
    final value = node[key];
    if (value == null) return null;
    if (value is! int) {
      throw ConfigException('"headless.$key" must be an integer');
    }
    if (value < 1) {
      throw ConfigException('"headless.$key" must be >= 1');
    }
    return value;
  }

  /// A ratio knob in `[0.0, 1.0]` (gh-2892): YAML scalars arrive as int
  /// (`0` — the legacy-restore value) or double; both parse, everything
  /// else (and anything outside the unit interval) throws at boot.
  static double? _unitRatio(Map node, String key) {
    final value = node[key];
    if (value == null) return null;
    if (value is! num) {
      throw ConfigException('"headless.$key" must be a number in [0.0, 1.0]');
    }
    final ratio = value.toDouble();
    if (ratio < 0.0 || ratio > 1.0) {
      throw ConfigException('"headless.$key" must be in [0.0, 1.0]');
    }
    return ratio;
  }

  String toYaml() =>
      'headless:\n'
      '  shellJobDrainMs: $shellJobDrainMs\n'
      '  shellJobQuietMs: $shellJobQuietMs\n'
      '  compactOnExit: $compactOnExit\n'
      '${_nonDefaultYaml()}';

  /// The gh-2892 knobs, only when off their defaults (the legacy
  /// `toYaml` shape stays byte-stable for default configs).
  String _nonDefaultYaml() {
    final lines = <String>[
      if (compactOnExitMinWindowRatio != defaultCompactOnExitMinWindowRatio)
        '  compactOnExitMinWindowRatio: $compactOnExitMinWindowRatio',
      if (compactOnExitTimeoutSeconds != defaultCompactOnExitTimeoutSeconds)
        '  compactOnExitTimeoutSeconds: $compactOnExitTimeoutSeconds',
      if (compactOnExitAlways) '  compactOnExitAlways: true',
    ];
    return lines.isEmpty ? '' : '${lines.join('\n')}\n';
  }
}

/// gh-2892 AC1: the `FA_COMPACT_ON_EXIT` env twin of the
/// `--[no-]compact-on-exit` flag (the `FA_LOG_FILE` ↔ `--log-file`
/// parity pattern): `1`/`true`/`on` force the exit pass on,
/// `0`/`false`/`off` force it off, absent/blank carries no intent (null).
/// A malformed value fails fast naming the variable — never silently
/// ignored (E1).
bool? compactOnExitFromEnv(Map<String, String> env) {
  final raw = env['FA_COMPACT_ON_EXIT'];
  if (raw == null || raw.trim().isEmpty) return null;
  switch (raw.trim().toLowerCase()) {
    case '1':
    case 'true':
    case 'on':
      return true;
    case '0':
    case 'false':
    case 'off':
      return false;
    default:
      throw ConfigException(
        'invalid FA_COMPACT_ON_EXIT: "$raw" '
        '(expected 0/false/off or 1/true/on)',
      );
  }
}

/// gh-2892 AC1: the exit-compaction switch precedence — the CLI flag
/// wins, then the `FA_COMPACT_ON_EXIT` env twin, then the config's
/// `headless.compactOnExit`, then the default (`true`).
bool resolveCompactOnExit({bool? flag, bool? env, bool config = true}) =>
    flag ?? env ?? config;

/// What one round of the headless background-job drain does right now
/// (gh-1459). Pure — unit-tested directly.
enum HeadlessDrainAction {
  /// Active jobs exist and the ceiling still has budget: keep draining.
  drain,

  /// Nothing active: the run may exit.
  exit,

  /// The wall-clock ceiling is spent (or disabled): detach with the
  /// waiting summary — the documented degradation, never a hang.
  detach,
}

/// The drain decision for one round (gh-1459): active jobs keep draining
/// while the ceiling has budget; nothing active exits; a spent ceiling
/// detaches. With [shellDrainDisabled] (`shellJobDrainMs: 0`) the kill
/// switch is shell-job-scoped: shell jobs detach immediately, while the
/// pre-gh-1459 subagent drain stays unconditional (the `0` edge never
/// detaches more than the predecessor did for subagent-only waits).
/// Pure — unit-tested directly.
HeadlessDrainAction headlessJobDrainAction({
  required bool hasActiveSubAgents,
  required bool hasActiveShellJobs,
  required DateTime now,
  required DateTime deadline,
  bool shellDrainDisabled = false,
}) {
  if (!hasActiveSubAgents && !hasActiveShellJobs) {
    return HeadlessDrainAction.exit;
  }
  if (shellDrainDisabled) {
    // Shell-job-scoped kill switch: a live shell job detaches at once;
    // in-flight subagents keep the legacy unconditional drain.
    return hasActiveShellJobs
        ? HeadlessDrainAction.detach
        : HeadlessDrainAction.drain;
  }
  if (!now.isBefore(deadline)) return HeadlessDrainAction.detach;
  return HeadlessDrainAction.drain;
}

/// The cause clause of the drain's detach line (gh-1459): the wall-clock
/// ceiling when it spent the budget, the defensive reaction cap when the
/// loop exhausted while the ceiling still had one — never a
/// misattribution. Pure — unit-tested directly.
String headlessDrainDetachCause({
  required int drainMs,
  required bool reactionCapEnded,
}) => reactionCapEnded
    ? 'reaction cap ($headlessDrainReactionCap reactions)'
    : 'drain ceiling ($drainMs ms)';

/// gh-3227 AC4: whether the drain saw background work spawned AFTER the
/// tracked high-water marks — a shell job started more recently than
/// [shellStartedHighWater], or a subagent id outside [knownSubagentIds].
/// Pure — unit-tested directly.
bool headlessDrainSpawnedNewWork({
  required DateTime? shellStartedHighWater,
  required Iterable<DateTime> shellStartedAts,
  required Set<String> knownSubagentIds,
  required Iterable<String> subagentIds,
}) {
  for (final startedAt in shellStartedAts) {
    if (shellStartedHighWater == null ||
        startedAt.isAfter(shellStartedHighWater)) {
      return true;
    }
  }
  for (final id in subagentIds) {
    if (!knownSubagentIds.contains(id)) return true;
  }
  return false;
}

/// gh-3227 AC4: the refreshed drain deadline after a reaction turn
/// spawned new background work — `max(deadline, now + [drainMs])`, so the
/// new stage gets a FULL window from the reaction turn's completion while
/// an already-running job keeps its original (earlier) boundary. Pure —
/// unit-tested directly.
DateTime headlessDrainRefreshedDeadline({
  required DateTime deadline,
  required DateTime now,
  required int drainMs,
}) {
  final refreshed = now.add(Duration(milliseconds: drainMs));
  return refreshed.isAfter(deadline) ? refreshed : deadline;
}

/// The defensive reaction-turn safety cap of the headless drain
/// (gh-2869 I3): the loop's ONLY iteration bound, counted in actual
/// reaction runs started (a settled job's or a steered liveness
/// notice's reaction turn) — never raw timer wakes, early OS wakes, or
/// probe-skipped quiet crossings. It exists so a pathological synthetic
/// clock/test double (or a genuinely runaway reaction loop) fails fast
/// instead of hanging; the wall-clock `shellJobDrainMs` deadline stays
/// the primary bound and the cap cannot fire during normal
/// `shellJobDrainMs`/`shellJobQuietMs` operation: it scales above
/// `ceil(drainMs / quietMs) + maxJobs` for every supported cadence
/// (30m at 1m ≈ 29 crossings + settles < 64).
const int headlessDrainReactionCap = 64;

/// The early-wake tolerance of the drain's forward sleep (gh-2869 I2):
/// a wake landing this close to its boundary counts as arrived. Real
/// OS timers undershoot `Future.delayed(d)` by 1–20 ms on the wall
/// clock (monotonic kernel timer vs CLOCK_REALTIME slack/NTP slew);
/// treating that as arrival keeps one boundary from spinning through
/// unconsumed loop iterations (AC1 covers wakes 1..25 ms early).
const int headlessDrainEarlyWakeToleranceMs = 25;

/// The boundary one headless-drain forward sleep targets (gh-2869 I2):
/// `now + wake` — the next quiet crossing or the deadline, whichever
/// [headlessDrainRoundSleep]'s `wakeIn` bound made nearer — except the
/// clamped instant wake with NO due crossing ([steerDue] false, the
/// run-38120494810 zero-spin clamp), which sleeps the remaining ceiling
/// and so targets [deadline] itself. A due instant steer wake targets
/// `now`: the boundary is already reached and the crossing is consumed
/// right after the round. Pure — unit-tested directly.
DateTime headlessDrainSleepBoundary({
  required DateTime now,
  required Duration wake,
  required bool steerDue,
  required DateTime deadline,
}) => wake <= Duration.zero && !steerDue ? deadline : now.add(wake);

/// Whether a wake landed at (or tolerably within
/// [headlessDrainEarlyWakeToleranceMs] of) its [boundary] (gh-2869 I2):
/// an OS timer waking `Future.delayed(d)` a few ms early must never
/// leave the drain spinning unconsumed iterations — the boundary counts
/// as reached and the pending crossing is consumed on cadence. A wake
/// beyond the tolerance is NOT arrived: the caller re-sleeps the
/// strictly-positive remainder `boundary - after`. Pure — unit-tested
/// directly.
bool headlessDrainBoundaryReached({
  required DateTime after,
  required DateTime boundary,
}) => !after.isBefore(
  boundary.subtract(
    const Duration(milliseconds: headlessDrainEarlyWakeToleranceMs),
  ),
);

/// The quiet-threshold bucket of a job's [elapsedMs] reading (gh-1459
/// ask #4): `elapsedMs ~/ quietMs`, with two edge clauses. A
/// non-positive [quietMs] disables liveness (bucket 0). And with an
/// [earlyWakeToleranceMs] (gh-2869 I2 coherent arrival), a reading
/// sitting within the tolerance of the NEXT threshold counts that
/// threshold as crossed — the same tolerance the drain's forward sleep
/// uses to declare its boundary reached, so an OS timer waking a few ms
/// early consumes the bucket on cadence instead of spinning an
/// unconsumed round. The caller passes its raw reading (negative
/// allowed — a fake clock sitting behind `startedAt` clamps to 0).
/// Pure — unit-tested directly.
int headlessLivenessBucket({
  required int elapsedMs,
  required int quietMs,
  int earlyWakeToleranceMs = 0,
}) {
  if (quietMs <= 0) return 0;
  final nudged = elapsedMs + earlyWakeToleranceMs;
  if (nudged <= 0) return 0;
  return nudged ~/ quietMs;
}

/// The ceiling sleep of one headless drain round (gh-1459): [wake] — the
/// pure `wakeIn` bound — unless it is a non-positive instant wake with NO
/// due liveness crossing ([steerDue] false). A zero/negative
/// `Future.delayed` completes at once, and a round that neither settles a
/// job nor consumes a crossing then burns the 10-round cap before the
/// wall ceiling spends a millisecond — the 2026-10-11 red main (run
/// 38120494810, hostile-env leg): a never-settling job detached on
/// 'round cap (10 rounds)' instead of the documented 'drain ceiling'.
/// Such a round sleeps the [remainingCeiling] instead, so a never-settling
/// job always reaches its ceiling; a due steer keeps the instant wake (the
/// steer fires right after the round, on cadence). Pure — unit-tested
/// directly.
Duration headlessDrainRoundSleep({
  required Duration wake,
  required bool steerDue,
  required Duration remainingCeiling,
}) {
  if (wake > Duration.zero || steerDue) return wake;
  return remainingCeiling;
}

/// What the drain's liveness leg does for one still-running awaited shell
/// job right now (gh-1459 ask #4). Pure — unit-tested directly.
enum HeadlessLivenessAction {
  /// A new quiet threshold was crossed and the model has not probed the
  /// job since the last consumption point: steer ONE notice now.
  steer,

  /// A threshold crossed but the model probed the job (its own
  /// `bash_job status/output`) since the last consumption point: skip
  /// this crossing — it is consumed, so the next steer waits for the
  /// NEXT threshold (never a per-timer retry of the same one).
  skip,

  /// No new threshold crossed yet (or liveness disabled): keep waiting.
  wait,
}

/// The liveness decision for one still-running job (gh-1459 ask #4):
/// [elapsedMs] measured from the job's start, bucketed by [quietMs];
/// [lastConsumedBucket] is the last bucket already steered or skipped;
/// [probedSinceLastConsumption] is whether the model probed the job
/// after that consumption. Pure — unit-tested directly.
HeadlessLivenessAction headlessJobLivenessAction({
  required int elapsedMs,
  required int quietMs,
  required int lastConsumedBucket,
  required bool probedSinceLastConsumption,
}) {
  if (quietMs <= 0) return HeadlessLivenessAction.wait;
  final bucket = elapsedMs ~/ quietMs;
  if (bucket == 0 || bucket <= lastConsumedBucket) {
    return HeadlessLivenessAction.wait;
  }
  if (probedSinceLastConsumption) return HeadlessLivenessAction.skip;
  return HeadlessLivenessAction.steer;
}

/// The elapsed clause of the liveness notice (gh-1459 ask #4): "12m"
/// from the first minute up, "45s" below it. A negative input (the
/// fake-clock test seam — `ShellJobEntry.startedAt` is real
/// `DateTime.now()` while the waiting clock may sit behind it) clamps
/// to "0s", never a "-3s" clause. Pure — unit-tested directly.
String headlessLivenessElapsedText(Duration elapsed) {
  final clamped = elapsed.inMilliseconds < 0 ? 0 : elapsed.inMilliseconds;
  final d = Duration(milliseconds: clamped);
  return d.inMinutes >= 1 ? '${d.inMinutes}m' : '${d.inSeconds}s';
}

/// How many job ids the drain-entry notice lists before folding the rest
/// into a `…+N more` clause — bounded like every other job notice.
const _drainNoticeMaxListedIds = 5;

/// The model-facing drain-entry notice (gh-2494): the ONE
/// `<system-notice>` the headless drain emits at its first round with
/// live, notification-eligible shell jobs, alongside the host
/// `⏳ waiting` line. It teaches the end-turn contract at the decision
/// point: the run stays alive, ending/continuing to end the turn is
/// correct, a settle starts the reaction turn. The wording keeps the
/// honest fallbacks — quiet liveness notices only when
/// `headless.shellJobQuietMs > 0`, and the ceiling/round-cap detach
/// clause; it never promises a wake after drain disable, detach, or
/// process death.
///
/// Pure text over bounded primitives — job ids/counts and configuration
/// facts ONLY. There is deliberately no command/log parameter: a command
/// body, log tail, or secret-shaped value cannot ride this notice (the
/// IT-3 canary contract). Delivered through the cap-exempt notice lane
/// (`Agent.steerNotice`), so it reaches the model at the settle reaction
/// run's start poll — never its own model turn.
String headlessDrainActiveNoticeText({
  required List<String> jobIds,
  required int quietMs,
  required int drainMs,
}) {
  final listed = jobIds.length <= _drainNoticeMaxListedIds
      ? jobIds.join(', ')
      : '${jobIds.take(_drainNoticeMaxListedIds).join(', ')} '
            '…+${jobIds.length - _drainNoticeMaxListedIds} more';
  final quietLine = quietMs > 0
      ? 'Interim quiet-liveness notices are configured (every '
            '${headlessLivenessElapsedText(Duration(milliseconds: quietMs))}).'
      : 'Interim quiet-liveness notices are off '
            '(headless.shellJobQuietMs: 0).';
  final ceilingLine = drainMs > 0
      ? 'If the drain ceiling '
            '(${headlessLivenessElapsedText(Duration(milliseconds: drainMs))}) '
            'is reached first, the job detaches (keeps running) and the '
            'run exits without its result.'
      : 'Shell-job draining is disabled (headless.shellJobDrainMs: 0).';
  return '<system-notice>\n'
      'Background shell-job drain active: ${jobIds.length} job(s) still '
      'running ($listed). The run stays alive waiting for them — ending '
      '(or keeping ended) your turn is correct; do not sleep or poll '
      'bash_job in a loop. A job settle starts your next turn '
      'automatically: read its result once, then finish. $quietLine '
      '$ceilingLine\n'
      '</system-notice>';
}
