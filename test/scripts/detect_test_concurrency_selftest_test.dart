// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-3227 AC1: the shared cgroup-aware test-concurrency detector keeps its
/// synthetic sysfs/procfs fixture contracts green in every `dart test` run.
///
/// `scripts/detect_test_concurrency_selftest.sh` drives
/// `scripts/lib/detect_test_concurrency.sh` (sourced by ci_fast_gate.sh AND
/// run_sharded_tests.sh) through fixture trees — the gh-3209 regression
/// (nproc=333 inside a 4-vCPU/16-GB Actions container → 166 isolates per
/// shard → runner OOM) stays red, the idle-host EMPTY package-default
/// contract stays green. The `check_lockfiles_gate_test.dart` pattern: the
/// enforcing script runs from a test so it cannot rot between static-gate
/// runs.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('detect_test_concurrency selftest: cgroup caps bound the fan-out, the '
      'EMPTY idle contract survives (gh-3227 AC1)', () {
    final result = Process.runSync(
      'bash',
      ['scripts/detect_test_concurrency_selftest.sh'],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(
      result.exitCode,
      0,
      reason:
          'the concurrency selftest must pass — a rotting guard is '
          'worse than no guard (#1100 pattern). stderr:\n${result.stderr}',
    );
    expect(result.stdout, contains('v2_quad -> 4'));
    expect(result.stdout, contains('naked_333 -> 16'));
    expect(
      result.stdout,
      contains('all red exits stay red, green paths stay green'),
    );
  });

  test('ci_fast_gate.sh sources the shared detector (no copy drift)', () {
    final gate = File('scripts/ci_fast_gate.sh').readAsStringSync();
    expect(
      gate,
      contains('. scripts/lib/detect_test_concurrency.sh'),
      reason: 'the gate must run the SAME detection the sharded runner uses',
    );
    // The pre-gh-3227 local copy must be gone — a second definition would
    // shadow the shared (cgroup-aware) one.
    expect(
      gate,
      isNot(contains('detect_test_concurrency() {')),
      reason: 'a local re-definition would reintroduce the nproc blind spot',
    );
  });
}
