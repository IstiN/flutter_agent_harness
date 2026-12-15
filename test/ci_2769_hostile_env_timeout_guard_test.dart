// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-2769 — the `hostile-env` budget clears the leg's measured wall, and
/// the degraded-runner watchdog can actually see the leg.
///
/// CI run 49451824971 (tag `v1.0.881`, the release gate) red'd the ref:
/// `Hostile ambient env` was killed by its own job-level `timeout-minutes:
/// 15` at 15m11s — mid-suite, every completed test GREEN (a steady stream
/// of passing tests right up to the kill; nothing hung, nothing failed).
/// The Quality gate followed ("Quality gate FAILED: a leg is cancelled
/// (hostile-env)" — the leg is a PACKAGE leg, so dart_ok went false), the
/// whole publish chain was skipped, and `Advance vpinned marker` failed on
/// `E_PIN_PROVENANCE_MISSING` — the designed fail-closed protection
/// refusing to point vpinned at an unsigned draft release (symptom, not
/// cause). The gh-2290 watchdog DID dispatch a fresh allocation (run
/// 49455125976), but a fresh runner faces the same budget wall — this kill
/// mode is a budget defect, not a degraded-runner defect.
///
/// The budget sat at ~1.13x the leg's measured wall: the FULL
/// non-integration suite (`dart test --exclude-tags integration`) took
/// 13m19s (run 494761525) and 13m15s (run 49408912138) on the very same
/// commit `e0bb7e3` — ~11% headroom. A tag push fans out ~60 jobs at once
/// on the shared hosted pool, so checkout / `dart pub get` / LFS golden
/// materialization swings by minutes and tipped this run past 15:00. The
/// identical class gh-1778 fixed for `test-core`, gh-2389 for
/// `app-crap-gate` and gh-2399 for `static` (red release runs are triaged
/// and fixed structurally — never quarantined as flakes, AGENTS.md gh-1537
/// note).
///
/// Deliberately YAML-level asserts (the ci_static_gates_timeout_guard_test
/// pattern):
///  AC1  `hostile-env` declares `timeout-minutes` >= 25 — ~1.9x the
///       measured wall, inside the gh-1778 doctrine band ("sized for the
///       degraded worst case, not just the warm wall": test-core 20,
///       flutter-tests 20, integration-mock 25, pty 40); clears the
///       observed 15m11s kill with margin; a genuinely hung suite is still
///       killed loudly.
///  AC2  the timeout stays DECLARED — removing it would leave a hung leg
///       on GitHub's 360-minute default, burning the runner pool for hours.
///  AC3  the leg keeps its wiring (`needs`, the classifier `if`) — the
///       budget change must not disturb the gh-1551 skip path or the
///       #675/gh-1198 scoping.
///  AC4  the leg keeps its hostile ambient env block — the env vars ARE
///       the leg (#675: ambient reads must regress loudly; gh-1198 added
///       FA_PROVIDERS_QUEUE to the same block).
///  AC5  the watchdog keeps `hostile-env` in `needs` — with the budget
///       raised to 25, a timeout kill can land AFTER the watchdog's scan
///       (in-flight jobs are filtered out of the kill signature): the
///       gh-2389 invariant "they must all be in `needs` or the watchdog
///       fires before they settle", the same hole gh-2455 (binaries) and
///       gh-2538 (build-ios/macos) closed for their legs. Skipped legs
///       (PR arm, non-core/shared diffs) satisfy `needs` as `skipped` —
///       no added latency.
///  AC6  the Quality gate keeps `hostile-env:$R_HOSTILE` in its package
///       verdict list — a cancelled hostile-env must keep reding the
///       aggregate (that is exactly what surfaced this incident through
///       the ci-red-report leg); narrowing the gate would dodge the
///       signal instead of fixing the budget.
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

const ci = '.github/workflows/ci.yml';

/// The measured wall on the very commit that red'd (e0bb7e3): run
/// 494761525 finished in 13m19s, run 49408912138 in 13m15s. The kill run
/// 49451824971 died at 15m11s.
const healthyWallMinutes = 13.4;

/// The new job budget — ~1.9x the measured wall (the gh-1778 doctrine
/// band: integration-mock 25, test-core 20, flutter-tests 20); clears the
/// observed 15m11s kill with margin.
const minJobTimeoutMinutes = 25;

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

void main() {
  final ciText = read(ci);
  final hostile = job('hostile-env');
  final watchdog = job('watchdog');

  group('AC1/AC2 — the hostile-env budget clears the measured wall', () {
    test(
      'AC1: timeout-minutes >= 25 (measured wall ~13.4 min, gh-1778 band)',
      () {
        final v = hostile['timeout-minutes'];
        final timeout = v is int ? v : int.tryParse(v.toString());
        expect(
          timeout,
          isNotNull,
          reason: 'the job must keep an explicit timeout — see AC2',
        );
        expect(
          timeout,
          greaterThanOrEqualTo(minJobTimeoutMinutes),
          reason:
              'run 49451824971 (tag v1.0.881): the leg was killed by its '
              'own timeout-minutes: 15 at 15m11s with every completed test '
              'GREEN — the same commit e0bb7e3 measured 13m19s (run '
              '494761525) and 13m15s (run 49408912138), ~11% headroom; the '
              'tag fan-out (~60 jobs on the shared pool) swings checkout / '
              'pub get / LFS materialization by minutes. 25 min is ~1.9x '
              'the wall, in the gh-1778 doctrine band (integration-mock '
              '25, test-core 20), and still kills a genuinely hung suite '
              'loudly',
        );
      },
    );

    test('AC2: the timeout is still declared (no 360-minute default)', () {
      expect(
        hostile.containsKey('timeout-minutes'),
        isTrue,
        reason:
            'removing the budget entirely would let a hung leg burn '
            "GitHub's default 360 minutes before any remedy fires",
      );
    });
  });

  group('AC3/AC4 — the leg identity is untouched', () {
    test('AC3: hostile-env keeps its data dependencies and classifier if', () {
      expect(
        needsOf(hostile),
        containsAll(<String>['release-pending', 'release-dedupe', 'changes']),
        reason:
            'the gh-1551 release pre-checks decide the skip path and the '
            'changes classifier scopes the leg to core/shared diffs — '
            'the budget fix must not disturb the wiring',
      );
      final condition = hostile['if'].toString();
      expect(
        condition,
        contains("needs.changes.outputs.core == 'true'"),
        reason: 'the #675 scoping: only core/shared diffs run the leg',
      );
      expect(
        condition,
        contains('needs.changes.outputs.shared'),
        reason: 'the gh-1198 scoping keeps shared diffs covered too',
      );
    });

    test(
      'AC4: the hostile ambient env block is intact (the env IS the leg)',
      () {
        final env = hostile['env'];
        expect(
          env,
          isA<YamlMap>(),
          reason: '#675: the hostile block must stay',
        );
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
              'of them must regress HERE, not only on the runner',
        );
      },
    );
  });

  group('AC5/AC6 — the watchdog sees the leg; the gate still reds it', () {
    test(
      'AC5: watchdog.needs contains hostile-env (the gh-2389 invariant)',
      () {
        expect(
          needsOf(watchdog),
          contains('hostile-env'),
          reason:
              'with the budget at 25 a timeout kill can land AFTER the '
              'watchdog scan (in-flight jobs are filtered out of the kill '
              'signature) — the same hole gh-2455 (binaries) and gh-2538 '
              '(build-ios/macos) closed; skipped legs satisfy needs as '
              'skipped, so the PR arm pays no latency',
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
            'this incident through the ci-red-report leg; narrowing the '
            'gate would dodge the signal instead of fixing the budget',
      );
    });
  });
}
