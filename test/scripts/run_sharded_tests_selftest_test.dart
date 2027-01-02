// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-3227 AC2/AC3: `scripts/run_sharded_tests.sh` — the canonical
/// cgroup-aware sharded runner — keeps its fail-closed contracts green in
/// every `dart test` run.
///
/// The selftest drives the runner with a fake `dart` on PATH and a temp
/// fixture cwd, so no repo suite runs here. It pins the gh-3224 hole shut
/// (a bad shard index or empty selection NEVER degrades to bare
/// `dart test` over the whole repository), the gh-3209 cap (a 4-vCPU
/// cgroup fixture bounds `--concurrency` despite a lying nproc=333), and
/// the AC3 LFS pointer-PNG detection. The `check_lockfiles_gate_test.dart`
/// pattern: run the enforcing script from a test so it cannot rot between
/// static-gate runs.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('run_sharded_tests selftest: fail-closed shard invocation, cgroup-aware '
      'concurrency, LFS pointer detection (gh-3227 AC1/AC2/AC3)', () {
    final result = Process.runSync(
      'bash',
      ['scripts/run_sharded_tests_selftest.sh'],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(
      result.exitCode,
      0,
      reason:
          'the sharded-runner selftest must pass — a rotting guard is '
          'worse than no guard (#1100 pattern). stderr:\n${result.stderr}',
    );
    expect(
      result.stdout,
      contains('fail-closed contracts hold, green paths green'),
    );
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('run_sharded_tests.sh refuses an out-of-range shard index on the '
      'live manifest (AC2, real tree)', () {
    final result = Process.runSync(
      'bash',
      [
        'scripts/run_sharded_tests.sh',
        '--unit',
        '--dry-run',
        '--skip-lfs',
        '--shards',
        '0,4',
      ],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('out of range 0..3'));
    expect(result.stderr, contains('(0-indexed)'));
    expect(
      result.stdout,
      isNot(contains('[dry-run] shard 4')),
      reason: 'an out-of-range index must fail before any shard work',
    );
  });

  test('ci_fast_gate.sh + run_sharded_tests.sh share ONE detector', () {
    final runner = File('scripts/run_sharded_tests.sh').readAsStringSync();
    expect(
      runner,
      contains('. "\$HERE/lib/detect_test_concurrency.sh"'),
      reason: 'the runner must source the shared cgroup-aware detector',
    );
    expect(
      runner,
      isNot(contains('detect_test_concurrency() {')),
      reason: 'a local re-definition would reintroduce the nproc blind spot',
    );
  });
}
