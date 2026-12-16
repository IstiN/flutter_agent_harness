// gh-2777 — the shard duration-budget gate must scope its `did not run`
// check to the invocation's OWN shards.
//
// CI run 49784021566 (PR validation of ai/gh-2773) auto-filed issue #2777
// with EMPTY breach tables: no shard breached anything — the pty
// `pty-coverage-gate` invocation of scripts/check_shard_durations.py read
// the ONE shared budgets file, which by then also carried the hostile-env
// leg's `hostile-0..3` entries (gh-2773), and the gate's blanket
// `budgeted shard did not run` check failed 4x on shards that leg never
// runs. The [ENH] auto-filer posts `issue_body(breaches=[], ...)` for
// exactly that failure shape — header tables with no rows. The gate
// itself (gate-side `--expect`, self-tested in
// scripts/duration_budget_selftest.sh AC8-AC10) now scopes the check;
// this test pins the WORKFLOW side so the wiring cannot rot:
//
//  AC1  every `check_shard_durations.py` invocation in ci.yml passes
//       `--expect` (comma-separated, no spaces) — an unscoped invocation
//       falls back to the blanket check and false-fails on the other
//       legs' budget entries the moment a second leg is budgeted;
//  AC2  the union of expected ids across invocations equals the budgets
//       file's shard ids exactly — a budget nobody expects can silently
//       disappear from the ratchet (the exact hole the blanket check
//       existed to close), and an expectation with no budget is a
//       phantom;
//  AC3  the pty gate (job `pty-coverage-gate`) expects exactly the
//       `pty-integration-linux` matrix shards — the expectation stays
//       glued to the job's own fan-out instead of a hand-copied list.
import 'dart:io';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

const ci = '.github/workflows/ci.yml';
const budgetsPath = 'scripts/test_shard_budgets.json';
const ptyLegJob = 'pty-integration-linux';
const ptyGateJob = 'pty-coverage-gate';

/// `--expect` ids must be a comma-separated list with no spaces — the
/// regex-parsable form the workflow uses (`--expect 0,1,2 \`).
final expectRe = RegExp(r'--expect\s+([\w-]+(?:,[\w-]+)*)');

/// Unwrap shell line continuations so an invocation is one string.
String unwrap(String run) => run.replaceAll('\\\n', ' ');

/// Every `check_shard_durations.py` invocation in the workflow, keyed by
/// the job that carries it. Comment mentions have no `--budgets` flag —
/// only real invocations do.
Map<String, Set<String>> invocationsByJob(YamlMap jobs) {
  final found = <String, Set<String>>{};
  jobs.forEach((jobId, job) {
    if (job is! YamlMap) return;
    final steps = job['steps'];
    if (steps is! YamlList) return;
    for (final step in steps) {
      if (step is! YamlMap) continue;
      final run = step['run'];
      if (run is! String) continue;
      final flat = unwrap(run);
      if (!flat.contains('check_shard_durations.py')) continue;
      if (!flat.contains('--budgets')) continue; // comment/doc mention
      if (flat.contains('--update-budgets')) continue; // local-only tool mode
      final m = expectRe.firstMatch(flat);
      found[jobId.toString()] = m == null
          ? <String>{}
          : m.group(1)!.split(',').toSet();
    }
  });
  return found;
}

Set<String> budgetIds() =>
    (jsonDecode(read(budgetsPath))['shards'] as Map<String, dynamic>).keys
        .toSet();

Set<String> matrixShards(YamlMap jobs) {
  final job = jobs[ptyLegJob];
  if (job is! YamlMap) throw StateError('job $ptyLegJob missing from $ci');
  final shard =
      ((job['strategy'] as YamlMap)['matrix'] as YamlMap)['shard'] as YamlList;
  return shard.map((s) => s.toString()).toSet();
}

void main() {
  final root = loadYaml(read(ci)) as YamlMap;
  final jobs = root['jobs'] as YamlMap;
  final invocations = invocationsByJob(jobs);

  test('AC1 ci.yml carries shard-budget gate invocations to pin', () {
    expect(
      invocations,
      isNotEmpty,
      reason:
          'no check_shard_durations.py invocation found in $ci — '
          'the gate was unwired or this test looks at the wrong keys',
    );
  });

  test('AC1 every gate invocation scopes --expect (gh-2777)', () {
    final unscoped = <String>[];
    invocations.forEach((job, ids) {
      if (ids.isEmpty) unscoped.add(job);
    });
    expect(
      unscoped,
      isEmpty,
      reason:
          'gate invocation(s) without --expect fall back to the '
          'blanket did-not-run check and false-fail on the other legs\' '
          'budget entries (run 49784021566 filed gh-2777)',
    );
  });

  test('AC2 expected ids cover every budgeted shard exactly', () {
    final expected = invocations.values.expand((s) => s).toSet();
    final budgets = budgetIds();
    final orphans = budgets.difference(expected);
    final phantoms = expected.difference(budgets);
    expect(
      orphans,
      isEmpty,
      reason:
          'budgeted shard(s) $orphans are expected by NO ci.yml '
          'invocation — nobody owns them, so the shard can silently '
          'disappear from the ratchet; add its leg\'s --expect',
    );
    expect(
      phantoms,
      isEmpty,
      reason:
          'invocation(s) expect shard(s) $phantoms with no budget '
          'entry in $budgetsPath — the gate fails the moment they run',
    );
  });

  test('AC3 pty gate expects exactly its own matrix shards', () {
    final expected = invocations[ptyGateJob];
    expect(
      expected,
      isNotNull,
      reason: 'job $ptyGateJob carries no gate invocation',
    );
    expect(
      expected,
      matrixShards(jobs),
      reason:
          '$ptyGateJob\'s --expect must equal $ptyLegJob\'s matrix '
          'shard list — keep the expectation glued to the fan-out',
    );
  });
}
