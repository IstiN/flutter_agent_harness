// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-2773 IT-1 — the hostile leg's fastpass vs real-run decision follows
/// the ONE classifier (`scripts/ci_fast_gate.sh`, issue #194 AC7/E2).
///
/// The hostile leg skips (fastpass, green in seconds — E3) when a PR
/// touches only out-of-scope paths, and runs the real shard matrix when
/// the diff is core-touching or shared. The decision is EXACTLY the
/// changes-job mapping:
///
///     stages contain `test-core`            → core=true   → run
///     stages == all nine (unknown/scripts)  → shared=true → run
///     docs-only (`analyze` alone)           → neither     → skip
///
/// This probe runs `ci_fast_gate.sh --dry-run` in a THROWAWAY git repo
/// on synthetic path sets (a docs file, a lib file, a scripts file) and
/// asserts the fastpass/real-run decision for each — the same
/// classifier binary and rules CI uses (the ci_1267 slice-2 doctrine:
/// one classifier, one threshold set). No checkout mutation: everything
/// happens in a system-temp repo.
library;

import 'dart:io';

import 'package:test/test.dart';

const gateScript = 'scripts/ci_fast_gate.sh';

/// The ci.yml changes-job mapping (steps.paths): stage set → the
/// core/shared outputs the hostile leg's fastpass reads.
(bool, bool) stageOutputs(String stages) {
  final words = stages.trim().split(RegExp(r'\s+')).where((w) => w.isNotEmpty);
  final core = words.contains('test-core');
  final shared = words.length == 9;
  return (core, shared);
}

Future<(Directory, String)> tempRepo() async {
  final repo = await Directory.systemTemp.createTemp('gh-2773-classifier-');
  addTearDown(() => repo.deleteSync(recursive: true));
  Future<int> git(List<String> args, {String? stdin_}) async {
    final proc = await Process.run('git', args, workingDirectory: repo.path);
    expect(proc.exitCode, 0, reason: 'git ${args.join(" ")}: ${proc.stderr}');
    return proc.exitCode;
  }

  await git(['init', '-q']);
  await git(['config', 'user.email', 'probe@example.invalid']);
  await git(['config', 'user.name', 'probe']);
  Directory('${repo.path}/scripts').createSync();
  Directory('${repo.path}/docs').createSync();
  Directory('${repo.path}/lib').createSync();
  // The gate script itself, so the probe runs the SAME classifier rules,
  // plus the shared cgroup-aware concurrency detector it sources
  // (gh-3227: the gate now sources scripts/lib/detect_test_concurrency.sh
  // — the fixture mirrors the real scripts/ tree shape, otherwise the
  // source line dies with "No such file or directory" at gate line 134).
  File(gateScript).copySync('${repo.path}/scripts/ci_fast_gate.sh');
  Directory('${repo.path}/scripts/lib').createSync();
  File('scripts/lib/detect_test_concurrency.sh').copySync(
    '${repo.path}/scripts/lib/detect_test_concurrency.sh',
  );
  File('${repo.path}/docs/initial.md').writeAsStringSync('# baseline\n');
  await git(['add', '-A']);
  await git(['commit', '-qm', 'baseline']);
  final head = await Process.run('git', [
    'rev-parse',
    'HEAD',
  ], workingDirectory: repo.path);
  return (repo, (head.stdout as String).trim());
}

Future<String> dryRunStages(Directory repo, String base, String head) async {
  final proc = await Process.run(
    'bash',
    ['scripts/ci_fast_gate.sh', '--dry-run'],
    workingDirectory: repo.path,
    environment: {...Platform.environment, 'BASE_REF': base, 'HEAD_REF': head},
  );
  expect(proc.exitCode, 0, reason: 'dry-run failed: ${proc.stderr}');
  final line = (proc.stdout as String)
      .split('\n')
      .firstWhere((l) => l.startsWith('Fast gate scope:'));
  // The line shape ci.yml's paths step parses:
  // `Fast gate scope: auto → stages:<space-separated list>`
  return line.split('stages:').last;
}

Future<String> commitFile(Directory repo, String path, String content) async {
  File('${repo.path}/$path')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(content);
  final add = await Process.run('git', [
    'add',
    path,
  ], workingDirectory: repo.path);
  final commit = await Process.run('git', [
    'commit',
    '-qm',
    "add $path",
  ], workingDirectory: repo.path);
  expect(add.exitCode, 0, reason: add.stderr);
  expect(commit.exitCode, 0, reason: commit.stderr);
  final head = await Process.run('git', [
    'rev-parse',
    'HEAD',
  ], workingDirectory: repo.path);
  return (head.stdout as String).trim();
}

void main() {
  test('IT-1: docs-only diff → fastpass skip (no core, no shared)', () async {
    final (repo, base) = await tempRepo();
    final head = await commitFile(repo, 'docs/only.md', '# docs-only change\n');
    final (core, shared) = stageOutputs(await dryRunStages(repo, base, head));
    expect(core, isFalse, reason: 'docs paths never select test-core');
    expect(
      shared,
      isFalse,
      reason:
          'docs paths are not the unknown safe '
          'default — the hostile leg fastpasses green in seconds (E3)',
    );
  });

  test('IT-1: core-touching diff → real run (core=true)', () async {
    final (repo, base) = await tempRepo();
    final head = await commitFile(repo, 'lib/src/new.dart', 'void x() {}\n');
    final (core, shared) = stageOutputs(await dryRunStages(repo, base, head));
    expect(
      core,
      isTrue,
      reason:
          'lib/** selects test-core — the '
          'hostile shards MUST run (the poisoned-env invariant is '
          're-proven on every core-touching diff)',
    );
    expect(shared, isFalse);
  });

  test(
    'IT-1: scripts diff → real run (core=true covers the shared set)',
    () async {
      final (repo, base) = await tempRepo();
      final head = await commitFile(repo, 'scripts/tool.py', 'print(1)\n');
      final (core, shared) = stageOutputs(await dryRunStages(repo, base, head));
      expect(
        core,
        isTrue,
        reason:
            'scripts/** maps to the ALL-stages set '
            '(`test-core` among them, the unknown-path safe default E2) — '
            'the hostile leg runs. (ci.yml also derives shared=true when '
            'the stage list hits its fallback width; the leg\'s fastpass '
            'keys on core || shared, and core already covers it — the '
            'cube-kernel-live comment documents exactly this fallback.)',
      );
      expect(
        shared,
        isFalse,
        reason:
            'the live classifier emits 8 stages '
            '— the ci.yml width-9 shared derivation keys on its 9-word '
            'fallback list; core=true is the load-bearing output',
      );
    },
  );

  test(
    'IT-1: an unknown path fails SAFE into a real run (all stages)',
    () async {
      final (repo, base) = await tempRepo();
      final head = await commitFile(repo, 'weird/unknown.bin', 'bytes\n');
      final (core, shared) = stageOutputs(await dryRunStages(repo, base, head));
      expect(
        core,
        isTrue,
        reason:
            'classify_path: unknown → all (E2) — '
            'an unclassified diff can never skip the hostile leg',
      );
      expect(shared, isFalse);
    },
  );
}
