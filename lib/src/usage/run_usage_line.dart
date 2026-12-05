/// The per-leg token-usage exit line (gh-2632): ONE grep-able line at run
/// exit carrying the leg's economics — `token usage: requests=N input=X
/// inputCached=Y output=Z compactions=K duration=D` — so every captured
/// leg log carries the token totals the compaction lines alone never
/// summed (the 700K-vs-200K experiment had to be measured by hand).
///
/// [RunUsageMeter] aggregates the run's provider-reported usage inline
/// (architecture contract #6 — no provider changes): `requests` counts
/// every finished assistant turn, token sums cover ONLY turns whose usage
/// the provider reported (the same rule [UsageChainScanner] applies — a
/// provider that omits usage deserializes to [Usage.zero], so an
/// all-zero record is "not reported", never "reported zero"), and
/// compaction passes bump a plain counter at the moment their
/// `compacted:`/`auto-compacted:` marker renders. The line builder keeps
/// a fixed field order so leg-log parsing stays stable, and prints
/// `unknown` for token fields no turn reported — never zeros-as-data
/// (AC3).
library;

import '../compaction/cache_policy.dart' show formatPassDuration;
import '../types.dart';

/// The exact prefix the leg-log grep anchors on (AC5): single line,
/// `^token usage:`.
const String tokenUsageLinePrefix = 'token usage:';

/// Whether a turn's usage carries provider-reported counts. Mirrors the
/// usage-chain scanner's rule: AssistantMessage.usage is non-nullable and
/// providers that omit usage deserialize to Usage.zero.
bool usageReported(Usage usage) =>
    usage.totalTokens > 0 ||
    usage.input > 0 ||
    usage.output > 0 ||
    usage.cacheRead > 0 ||
    usage.cacheWrite > 0;

/// Builds the exit line: fixed field order (requests, input, inputCached,
/// output, compactions, duration), `unknown` for the token fields of a
/// leg whose provider never reported usage. [input] is the uncached
/// prompt tokens, [inputCached] the cache-read tokens — the split the
/// cache-busting experiments price. Compaction counts and duration are
/// always real (a zero compaction count is data, not a fabrication).
String tokenUsageLine({
  required int requests,
  int? input,
  int? inputCached,
  int? output,
  required int compactions,
  Duration? elapsed,
}) {
  String field(int? value) => value == null ? 'unknown' : '$value';
  final duration = elapsed == null
      ? null
      : formatPassDuration(elapsed.inMilliseconds) ??
            (elapsed.inMilliseconds <= 0 ? '0s' : null);
  final parts = [
    'requests=$requests',
    'input=${field(input)}',
    'inputCached=${field(inputCached)}',
    'output=${field(output)}',
    'compactions=$compactions',
    if (duration != null) 'duration=$duration',
  ];
  return '$tokenUsageLinePrefix ${parts.join(' ')}';
}

/// The per-leg aggregator: survives session switches (`/sessions` resets
/// the per-session [UsageAccumulator] — the leg's economics span every
/// session the process drove), fed by the run's turn funnel and the
/// compaction report funnel. Pure arithmetic — the CLI wiring decides
/// when to print.
final class RunUsageMeter {
  int _requests = 0;
  int _input = 0;
  int _inputCached = 0;
  int _output = 0;
  bool _hasReported = false;
  int _compactions = 0;
  DateTime? _startedAt;

  /// Finished assistant turns (provider requests that produced a turn
  /// end), reported or not — the request count stays honest when usage
  /// is missing.
  int get requests => _requests;

  /// Compaction passes whose marker line rendered this leg.
  int get compactions => _compactions;

  /// Whether at least one turn carried provider-reported usage.
  bool get hasReportedUsage => _hasReported;

  /// Leg start (the boot of the drive mode); `null` until marked — the
  /// duration clause is omitted then.
  DateTime? get startedAt => _startedAt;

  /// Marks the leg's wall-clock start (first mark wins — a runHeadless
  /// retry loop keeps the first mark).
  void markStart(DateTime at) => _startedAt ??= at;

  /// Elapsed leg wall time at [at] (defaults to now), `null` before
  /// [markStart]. The caller's clock seam rides in ([line]'s `at`) so a
  /// fake-clock harness stays consistent; a negative result (a test
  /// clock behind the start mark) clamps to zero — the same policy as
  /// `headlessLivenessElapsedText`.
  Duration elapsedAt(DateTime at) {
    if (_startedAt == null) return Duration.zero;
    final d = at.difference(_startedAt!);
    return d.isNegative ? Duration.zero : d;
  }

  /// Folds one finished assistant turn. Token sums grow ONLY on
  /// provider-reported usage (see [usageReported]).
  void addTurn(Usage usage) {
    _requests++;
    if (!usageReported(usage)) return;
    _hasReported = true;
    _input += usage.input;
    _inputCached += usage.cacheRead;
    _output += usage.output;
  }

  /// Bumps the compaction counter (called where the pass's
  /// `compacted:`/`auto-compacted:` marker renders — failed, no-op and
  /// local-trim passes print no marker and never count).
  void countCompaction() => _compactions++;

  /// The exit line for the leg so far (see [tokenUsageLine]). [at] is
  /// the wall-clock read for the duration clause (the caller's clock
  /// seam — `waitingClock()` on the CLI).
  String line({DateTime? at}) => tokenUsageLine(
    requests: _requests,
    input: _hasReported ? _input : null,
    inputCached: _hasReported ? _inputCached : null,
    output: _hasReported ? _output : null,
    compactions: _compactions,
    elapsed: _startedAt == null ? null : elapsedAt(at ?? DateTime.now()),
  );
}
