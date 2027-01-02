// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-3227 AC2 — `scripts/shard_files.py` fail-closed diagnostics.
///
/// The gh-3224 incident: an agent looped `for i in 1 2 3 4` over the
/// 0-indexed 4-shard manifest; for index 4 the script exited 1 with an
/// error printed to STDERR ONLY, so the unquoted `$(python3
/// scripts/shard_files.py … 4)` command substitution expanded to nothing
/// and bare `dart test` ran the ENTIRE 18,437-test suite as "shard-4"
/// (~20 m wall) while shard 0 never ran.
///
/// The AC: the out-of-range diagnostic must name the valid range
/// (`shard index 4 out of range 0..3 in … (0-indexed)`) so both humans
/// and agents see the fix immediately, and the failure stays fail-closed
/// (exit 1, empty stdout — never a partial selection a caller could
/// mistake for targets).
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

const _shardFiles = 'scripts/shard_files.py';
const _manifest = 'scripts/test_shards.json';

Future<ProcessResult> _run(List<String> args) => Process.run(
  'python3',
  [_shardFiles, ...args],
  stdoutEncoding: utf8,
  stderrEncoding: utf8,
);

void main() {
  int shardCount = 0;
  setUpAll(() async {
    final manifest = jsonDecode(await File(_manifest).readAsString()) as Map;
    shardCount = (manifest['shards'] as List).length;
    expect(shardCount, greaterThanOrEqualTo(2), reason: 'sanity');
  });

  test(
    'out-of-range shard index names the valid 0..N-1 range (gh-3227 AC2)',
    () async {
      final bad = shardCount; // first invalid index on an 0-indexed manifest
      final proc = await _run([_manifest, '$bad']);
      expect(proc.exitCode, 1);
      // gh-3224: stdout MUST stay empty — the agent's unquoted $(…) must
      // never receive a partial target list to expand into `dart test`.
      expect(proc.stdout, isEmpty);
      final err = proc.stderr as String;
      expect(err, contains('shard index $bad out of range'));
      expect(err, contains('0..${shardCount - 1}'));
      expect(err, contains('(0-indexed)'));
      expect(err, contains(_manifest));
    },
  );

  test(
    'negative and non-integer indices fail closed with the same range',
    () async {
      for (final bad in const ['-1', 'not-a-number']) {
        final proc = await _run([_manifest, bad]);
        expect(proc.exitCode, 1, reason: 'index "$bad" must fail');
        expect(proc.stdout, isEmpty, reason: 'index "$bad"');
        expect(
          proc.stderr,
          contains('0..${shardCount - 1}'),
          reason: 'index "$bad" must name the valid range',
        );
      }
    },
  );

  test(
    'valid boundary indices still select targets (no behavior change)',
    () async {
      for (final good in ['0', '${shardCount - 1}']) {
        final proc = await _run([_manifest, good]);
        expect(proc.exitCode, 0, reason: 'index $good is valid');
        expect((proc.stdout as String).trim(), isNotEmpty);
      }
    },
  );
}
