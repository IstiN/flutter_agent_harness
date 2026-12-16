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
// itself now scopes the check two ways (self-tested in
// scripts/duration_budget_selftest.sh AC8-AC15): `--expect` lists the
// caller's own shard ids (gh-2777, the pty leg), and `--shard-prefix`
// derives them from the budgets file's namespace (gh-278/gh-273, the
// hostile-env leg). This test pins the WORKFLOW side so the wiring
// cannot rot:
//
//  AC1  every `check_shard_durations.py` invocation in ci.yml scopes its
//       did-not-run check — `--expect` (comma-separated, no spaces) or
//       `--shard-prefix` — an unscoped invocation falls back to the
//       blanket check and false-fails on the other legs' budget entries;
//  AC2  the union of scoped ids across invocations equals the budgets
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

/// `--shard-prefix` namespaces a whole leg's report ids in the shared
/// budgets file (`--shard-prefix hostile-` owns hostile-0..3).
final prefixRe = RegExp(r'--shard-prefix\s+([\w-]+)');

/// One real `check_shard_durations.py` gate invocation in the workflow.
final class GateInvocation {
  GateInvocation(this.job, this.expectIds, this.shardPrefix);

  final String job;

  /// The `--expect` id list (empty when the invocation scopes by prefix).
  final Set<String> expectIds;

  /// The `--shard-prefix` namespace (empty when it scopes by --expect).
  final String shardPrefix;

  bool get scoped => expectIds.isNotEmpty || shardPrefix.isNotEmpty;
}

/// Unwrap shell line continuations so an invocation is one string.
String unwrap(String run) => run.replaceAll('\\\n', ' ');

/// Every `check_shard_durations.py` invocation in the workflow. Comment
/// mentions have no `--budgets` flag — only real invocations do.
List<GateInvocation> gateInvocations(YamlMap jobs) {
  final found = <GateInvocation>[];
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
      final expect = expectRe.firstMatch(flat);
      final prefix = prefixRe.firstMatch(flat);
      found.add(
        GateInvocation(
          jobId.toString(),
          expect == null
              ? <String>{}
              : expect.group(1)!.split(',').toSet(),
          prefix == null ? '' : prefix.group(1)!,
        ),
      );
    }
  });
  return found;
}

Set<String> budgetIds() =>
    (jsonDecode(read(budgetsPath))['shards'] as Map<String, dynamic>).keys
        .toSet();

/// The budgets ids a prefix-scoped invocation owns: keys under its
/// namespace whose remainder is a shard number this gate could have
/// produced (the gate derives the same set from its own reports at
/// runtime — scripts/check_shard_durations.py `budget_owned`).
Set<String> prefixOwnedIds(String prefix) => budgetIds()
    .where(
      (id) =>
          id.startsWith(prefix) &&
          RegExp(r'^\d+$').hasMatch(id.substring(prefix.length)),
    )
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
  final invocations = gateInvocations(jobs);

  test('AC1 ci.yml carries shard-budget gate invocations to pin', () {
    expect(
      invocations,
      isNotEmpty,
      reason:
          'no check_shard_durations.py invocation found in $ci — '
          'the gate was unwired or this test looks at the wrong keys',
    );
  });

  test('AC1 every gate invocation scopes its did-not-run check', () {
    final unscoped = invocations
        .where((inv) => !inv.scoped)
        .map((inv) => inv.job)
        .toList();
    expect(
      unscoped,
      isEmpty,
      reason:
          'gate invocation(s) without --expect/--shard-prefix fall back '
          'to the blanket did-not-run check and false-fail on the other '
          'legs\' budget entries (run 49784021566 filed gh-2777): '
          '$unscoped',
    );
  });

  test('AC2 scoped ids cover every budgeted shard exactly', () {
    final expected = <String>{};
    for (final inv in invocations) {
      expected.addAll(inv.expectIds);
      if (inv.shardPrefix.isNotEmpty) {
        expected.addAll(prefixOwnedIds(inv.shardPrefix));
      }
    }
    final budgets = budgetIds();
    final orphans = budgets.difference(expected);
    final phantoms = expected.difference(budgets);
    expect(
      orphans,
      isEmpty,
      reason:
          'budgeted shard(s) $orphans are expected by NO ci.yml '
          'invocation — nobody owns them, so the shard can silently '
          'disappear from the ratchet; add its leg\'s --expect or '
          '--shard-prefix',
    );
    expect(
      phantoms,
      isEmpty,
      reason:
          'invocation(s) scope shard(s) $phantoms with no budget '
          'entry in $budgetsPath — the gate fails the moment they run',
    );
  });

  test('AC3 pty gate expects exactly its own matrix shards', () {
    final ptyGate = invocations.where((inv) => inv.job == ptyGateJob).toList();
    expect(
      ptyGate,
      isNotEmpty,
      reason: 'job $ptyGateJob carries no gate invocation',
    );
    expect(
      ptyGate.map((inv) => inv.expectIds).toSet(),
      {matrixShards(jobs)},
      reason:
          '$ptyGateJob\'s --expect must equal $ptyLegJob\'s matrix '
          'shard list — keep the expectation glued to the fan-out',
    );
  });
}
