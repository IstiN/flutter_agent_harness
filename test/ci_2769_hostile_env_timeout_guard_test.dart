// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-2769 — the `hostile-env` budget clears the leg's measured wall, and
/// the degraded-runner watchdog can actually see the leg.
///
/// v1 (this guard's original form): CI run 49451824971 (tag `v1.0.881`,
/// the release gate) red'd the ref — the unsharded `Hostile ambient env`
/// job was killed by its own `timeout-minutes: 15` at 15m11s mid-suite,
/// every completed test GREEN; the Quality gate followed and the whole
/// publish chain was skipped. The 15-minute budget sat ~1.13x the leg's
/// measured wall (13m19s / 13m15s on the very same commit `e0bb7e3`) and
/// the v1 emergency fix raised it to 25 (the gh-1778 doctrine band).
///
/// v2 (gh-2773): the 25-minute budget was palliative — the leg's wall
/// grows monotonically with the suite, so every cap is a matter of time.
/// The structure now matches `test-core`: `hostile-shards` (matrix 0..3,
/// `ubuntu-24.04-arm`) runs the suite through the shared shard manifest,
/// and `hostile-env` is the fan-in that keeps the ONE required check
/// context. The budget doctrine is preserved but DERIVED: the per-shard
/// budget is sized for the same degraded-cache worst case that sized
/// test-core's 20 (the same suite, the same runner class — hostile runs
/// it WITHOUT the coverage tax, so it can never legitimately need more),
/// inside the sibling test-leg band; the old single-job 25 is gone and a
/// copy of it fails the band. The guard evolves, it is not deleted — its
/// original intent (leg wired into watchdog, timeout declared, hostile
/// env intact) is preserved verbatim below.
///
/// Deliberately YAML-level asserts (the ci_static_gates_timeout_guard_test
/// pattern):
///  AC1  `hostile-shards` declares `timeout-minutes` in the [15, 20]
///       doctrine band — the floor clears the degraded-cache setup worst
///       case (~14 min, the v1.0.621 evidence), the ceiling is
///       test-core's own budget for the same suite; a genuinely hung
///       shard is still killed loudly.
///  AC2  both hostile jobs keep their timeouts DECLARED — removing them
///       would leave a hung leg on GitHub's 360-minute default, burning
///       the runner pool for hours.
///  AC3  the leg keeps its wiring: the gh-1551 release pre-checks and
///       the #675/gh-1198 classifier scoping (core/shared) survive the
///       restructure — the fan-in gates on `always()` + pending/dedupe,
///       the scope fastpass gates the shard steps.
///  AC4  the leg keeps its hostile ambient env block — the env vars ARE
///       the leg (#675: ambient reads must regress loudly; gh-1198 added
///       FA_PROVIDERS_QUEUE to the same block). It lives on the shard
///       matrix job now; every shard runs under the identical poisoned
///       env.
///  AC5  the watchdog keeps `hostile-env` (the fan-in) in `needs` — a
///       timeout kill on a SHARD can land after the scan only if the
///       fan-in reports first, and the fan-in cannot succeed past a
///       failed shard: the gh-2389 invariant "they must all be in
///       `needs` or the watchdog fires before they settle" holds
///       transitively (fan-in needs the matrix). Skipped legs (PR arm,
///       non-core/shared diffs) satisfy `needs` as `skipped` — no added
///       latency.
///  AC6  the Quality gate keeps `hostile-env:$R_HOSTILE` in its package
///       verdict list — a cancelled/failed hostile shard still reds the
///       aggregate (that is exactly what surfaced the v1 incident
///       through the ci-red-report leg); narrowing the gate would dodge
///       the signal instead of fixing the structure.
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

const ci = '.github/workflows/ci.yml';
const shardJobId = 'hostile-shards';
const fanInJobId = 'hostile-env';

/// The per-shard doctrine band (v2): the floor clears the degraded-cache
/// setup worst case measured on test-core (gh-1778, ~14 min cold); the
/// ceiling is test-core's own budget — the same suite on the same runner
/// class, without hostile's coverage tax. The v1 single-job 25 is gone.
const minShardTimeoutMinutes = 15;
const maxShardTimeoutMinutes = 20;

YamlMap job(String jobId) {
  final root = loadYaml(read(ci)) as YamlMap;
  final jobs = root['jobs'] as YamlMap;
  final job = jobs[jobId];
  if (job is! YamlMap) throw StateError('job $jobId missing from $ci');
  return job;
}

Set<String> needsOf(YamlMap job) {
  final needs = job['needs'];
  return needs is YamlList
      ? needs.map((n) => n.toString()).toSet()
      : <String>{needs.toString()};
}

int? jobTimeout(YamlMap job) {
  final v = job['timeout-minutes'];
  return v is int ? v : (v is String ? int.tryParse(v) : null);
}

List<YamlMap> stepsOf(YamlMap job) =>
    (job['steps'] as YamlList).whereType<YamlMap>().toList();

void main() {
  final ciText = read(ci);
  final shards = job(shardJobId);
  final fanIn = job(fanInJobId);
  final watchdog = job('watchdog');

  group(
    'AC1/AC2 — the hostile budgets are declared and in the doctrine band',
    () {
      test('AC1: per-shard timeout-minutes in the [15, 20] band '
          '(test-core doctrine, NOT the interim 25)', () {
        final timeout = jobTimeout(shards);
        expect(
          timeout,
          isNotNull,
          reason: 'the shard job must keep an explicit timeout — see AC2',
        );
        expect(
          timeout,
          lessThanOrEqualTo(maxShardTimeoutMinutes),
          reason:
              'gh-2773: the ticket forbids a simple copy of the interim '
              'single-job 25 — the budget is derived from the measured '
              'shard wall with the test-core doctrine (~20 for the same '
              'suite on the same runner class, minus the coverage tax '
              'hostile never pays); a 25 here means the sharding was '
              'undone, not sized',
        );
        expect(
          timeout,
          greaterThanOrEqualTo(minShardTimeoutMinutes),
          reason:
              'run 49451824971 (tag v1.0.881) killed the unsharded leg '
              'at 15m11s with every completed test GREEN; a shard is '
              '~1/4 of that suite, but the DEGRADED-cache setup worst '
              'case (~14 min cold, the v1.0.621 evidence) is what the '
              'floor must clear — the gh-1778 doctrine: sized for the '
              'degraded worst case, not just the warm wall',
        );
      });

      test('AC2: both hostile jobs keep their timeouts declared '
          '(no 360-minute default)', () {
        expect(
          shards.containsKey('timeout-minutes'),
          isTrue,
          reason:
              'removing the budget entirely would let a hung leg burn '
              "GitHub's default 360 minutes before any remedy fires",
        );
        expect(
          fanIn.containsKey('timeout-minutes'),
          isTrue,
          reason:
              'the fan-in aggregates and gates — it too must never '
              'ride the 360-minute default',
        );
      });
    },
  );

  group('AC3/AC4 — the leg identity survives the restructure', () {
    test('AC3: the gh-1551 release pre-checks and the #675 classifier '
        'scoping are preserved', () {
      expect(
        needsOf(fanIn),
        containsAll(<String>['release-pending', 'release-dedupe', 'changes']),
        reason:
            'the gh-1551 release pre-checks decide the skip path and '
            'the changes classifier scopes the leg to core/shared '
            'diffs — the restructure must not disturb the wiring',
      );
      final fanInCondition = fanIn['if'].toString();
      expect(
        fanInCondition,
        contains('needs.release-pending.outputs.pending'),
        reason: 'an empty schedule tick skips the leg (gh-1551)',
      );
      expect(
        fanInCondition,
        contains('needs.release-dedupe.outputs.dedupe'),
        reason: 'a deduped release re-run skips the leg',
      );
      // The #675 scoping moved from the v1 job-level if into the shard
      // fastpass + the fan-in aggregate — assert it survives somewhere.
      final aggregate = stepsOf(fanIn).firstWhere(
        (s) =>
            (s['run'] as String?)?.contains('needs.hostile-shards.result') ??
            false,
      );
      final aggregateRun = aggregate['run'] as String;
      expect(
        aggregateRun,
        contains("needs.changes.outputs.core"),
        reason: 'the #675 scoping: only core/shared diffs run the leg',
      );
      expect(
        aggregateRun,
        contains('needs.changes.outputs.shared'),
        reason: 'the gh-1198 scoping keeps shared diffs covered too',
      );
      final fastpass = stepsOf(shards).first;
      final fastpassIf = fastpass['if']?.toString() ?? '';
      expect(
        fastpassIf,
        contains("needs.changes.outputs.core != 'true'"),
        reason:
            'the shard arm green-skips out-of-scope diffs at step level '
            '(the test-core pattern — a job-level matrix skip posts an '
            'unrendered check name)',
      );
    });

    test('AC4: the hostile ambient env block is intact on the shard job '
        '(the env IS the leg)', () {
      final env = shards['env'];
      expect(env, isA<YamlMap>(), reason: '#675: the hostile block must stay');
      final keys = (env as YamlMap).keys.map((k) => k.toString()).toSet();
      expect(
        keys,
        containsAll(<String>[
          'FA_PROVIDER_TYPE',
          'FA_PROVIDER_CONFIG',
          'FAH_PROVIDER',
          'FA_PROVIDERS_QUEUE',
        ]),
        reason:
            'the dmtools ai-teammate runner exports these; gh-1198 added '
            'FA_PROVIDERS_QUEUE to the same block — an ambient read of any '
            'of them must regress HERE, not only on the runner; every '
            'shard must run under the identical poisoned env',
      );
    });
  });

  group('AC5/AC6 — the watchdog sees the leg; the gate still reds it', () {
    test(
      'AC5: watchdog.needs contains hostile-env (the gh-2389 invariant)',
      () {
        expect(
          needsOf(watchdog),
          contains(fanInJobId),
          reason:
              'the watchdog must wait for the fan-in (which needs the '
              'matrix) before scanning — a shard timeout kill can land '
              'AFTER the scan otherwise; the fan-in cannot succeed past '
              'a failed shard, so a red shard still fails the leg '
              'loudly. Skipped legs (PR arm, non-core/shared diffs) '
              'satisfy needs as skipped — no added latency',
        );
      },
    );

    test('AC6: the Quality gate keeps hostile-env in its package verdicts', () {
      expect(
        ciText,
        contains('"hostile-env:\$R_HOSTILE"'),
        reason:
            'hostile-env is a PACKAGE leg: a cancelled run must red the '
            'aggregate (dart_ok=false) — that is exactly what surfaced '
            'the v1 incident through the ci-red-report leg; narrowing '
            'the gate would dodge the signal instead of fixing the '
            'structure',
      );
    });
  });
}
