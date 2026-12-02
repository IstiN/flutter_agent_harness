/// The `FA_COMPACTION__*` env overrides (gh-2582): the model-adjacent
/// compaction knobs for hosts WITHOUT a provider queue — review legs,
/// local headless runs, `fa serve`. Six variables map onto the same
/// tuning keys the `compaction:` yaml section drives:
///
/// - `FA_COMPACTION__SOFT_RATIO` → `compaction.softRatio` (0 < r < 1)
/// - `FA_COMPACTION__TRIGGER_RATIO` → `compaction.triggerRatio` (0 < r < 1)
/// - `FA_COMPACTION__RESERVE_TOKENS` → `compaction.reserveTokens` (int > 0)
/// - `FA_COMPACTION__KEEP_RECENT_TOKENS` → `compaction.keepRecentTokens`
/// - `FA_COMPACTION__HANDOVER__MAX_TOKENS` → `compaction.handOver.maxTokens`
/// - `FA_COMPACTION__HANDOVER__HYSTERESIS_TURNS` →
///   `compaction.handOver.hysteresisTurns`
///
/// Strict values — the SAME parsers and ranges the yaml section enforces,
/// with every error naming the env variable and the accepted range (AC2:
/// `FA_COMPACTION__SOFT_RATIO=1.5` fails at boot). An unknown
/// `FA_COMPACTION__*` variable is a boot error too — a typo must surface,
/// never silently run the default policy. The empty string counts as
/// unset (shells export empties liberally).
///
/// Precedence (documented in `docs/compaction.md`): queue entry block >
/// these env vars > project file > global file > the forWindow curve.
/// Pure Dart — the environment map is injected (no dart:io).
library;

import '../exceptions.dart';
import 'tuning.dart';

const _envPrefix = 'FA_COMPACTION__';

/// The per-knob variable names (the provenance surfaces name them).
const faCompactionSoftRatioEnvVar = '${_envPrefix}SOFT_RATIO';
const faCompactionTriggerRatioEnvVar = '${_envPrefix}TRIGGER_RATIO';
const faCompactionReserveTokensEnvVar = '${_envPrefix}RESERVE_TOKENS';
const faCompactionKeepRecentTokensEnvVar = '${_envPrefix}KEEP_RECENT_TOKENS';
const faCompactionHandOverMaxTokensEnvVar = '${_envPrefix}HANDOVER__MAX_TOKENS';
const faCompactionHandOverHysteresisEnvVar =
    '${_envPrefix}HANDOVER__HYSTERESIS_TURNS';

const _ratioVars = <String, String>{
  faCompactionSoftRatioEnvVar: 'softRatio',
  faCompactionTriggerRatioEnvVar: 'triggerRatio',
};

const _tokenVars = <String, String>{
  faCompactionReserveTokensEnvVar: 'reserveTokens',
  faCompactionKeepRecentTokensEnvVar: 'keepRecentTokens',
};

const _handOverVars = <String, String>{
  faCompactionHandOverMaxTokensEnvVar: 'maxTokens',
  faCompactionHandOverHysteresisEnvVar: 'hysteresisTurns',
};

/// All recognized variables, for the unknown-key check and the docs.
final List<String> faCompactionEnvVars = [
  ..._ratioVars.keys,
  ..._tokenVars.keys,
  ..._handOverVars.keys,
];

/// Parses the `FA_COMPACTION__*` overrides from [env]. Null when none is
/// set; a [CompactionTuning] with exactly the set knobs otherwise.
/// Throws [ConfigException] on a bad value, the ratio+reserve
/// combination, or an unknown `FA_COMPACTION__*` name.
CompactionTuning? parseCompactionEnvOverrides(Map<String, String> env) {
  final setVars = [
    for (final key in env.keys)
      if (key.startsWith(_envPrefix) && env[key]!.trim().isNotEmpty) key,
  ];
  if (setVars.isEmpty) return null;
  final unknown = [
    for (final key in setVars)
      if (!faCompactionEnvVars.contains(key)) key,
  ];
  if (unknown.isNotEmpty) {
    throw ConfigException(
      'unknown $_envPrefix* env variable(s) '
      '${unknown.map((k) => '"$k"').join(', ')} — recognized: '
      '${faCompactionEnvVars.join(', ')}',
    );
  }
  double? softRatio;
  double? triggerRatio;
  int? reserveTokens;
  int? keepRecentTokens;
  int? handOverMaxTokens;
  int? handOverHysteresisTurns;
  for (final entry in _ratioVars.entries) {
    final value = env[entry.key];
    if (value == null || value.trim().isEmpty) continue;
    final ratio = _parseRatio(value.trim(), envVar: entry.key);
    if (entry.value == 'softRatio') {
      softRatio = ratio;
    } else {
      triggerRatio = ratio;
    }
  }
  for (final entry in _tokenVars.entries) {
    final value = env[entry.key];
    if (value == null || value.trim().isEmpty) continue;
    final tokens = _parsePositiveInt(value.trim(), envVar: entry.key);
    if (entry.value == 'reserveTokens') {
      reserveTokens = tokens;
    } else {
      keepRecentTokens = tokens;
    }
  }
  for (final entry in _handOverVars.entries) {
    final value = env[entry.key];
    if (value == null || value.trim().isEmpty) continue;
    final tokens = _parsePositiveInt(value.trim(), envVar: entry.key);
    if (entry.value == 'maxTokens') {
      handOverMaxTokens = tokens;
    } else {
      handOverHysteresisTurns = tokens;
    }
  }
  if (triggerRatio != null && reserveTokens != null) {
    throw ConfigException(
      '$_envPrefix* env: FA_COMPACTION__TRIGGER_RATIO and '
      'FA_COMPACTION__RESERVE_TOKENS are mutually exclusive — the ratio '
      'already fixes the trigger line; set one of them',
    );
  }
  return CompactionTuning(
    softRatio: softRatio,
    triggerRatio: triggerRatio,
    reserveTokens: reserveTokens,
    keepRecentTokens: keepRecentTokens,
    handOverMaxTokens: handOverMaxTokens,
    handOverHysteresisTurns: handOverHysteresisTurns,
  );
}

/// The boot diagnostics line(s): `NAME=value` for every set variable —
/// the "boot-time diagnostics name the env source" channel (AC2/AC3).
/// Empty when nothing is set.
List<String> compactionEnvOverridesReport(Map<String, String> env) => [
  for (final key in faCompactionEnvVars)
    if (env[key] != null && env[key]!.trim().isNotEmpty) '$key=${env[key]}',
];

double _parseRatio(String value, {required String envVar}) {
  final parsed = double.tryParse(value);
  if (parsed == null || parsed <= 0 || parsed >= 1) {
    throw ConfigException(
      '$envVar: must be a number strictly between 0 and 1, got: "$value"',
    );
  }
  return parsed;
}

int _parsePositiveInt(String value, {required String envVar}) {
  final parsed = int.tryParse(value);
  if (parsed == null || parsed <= 0) {
    throw ConfigException('$envVar: must be a positive integer, got: "$value"');
  }
  return parsed;
}
