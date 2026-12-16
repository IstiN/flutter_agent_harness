// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-2773 AC2 — the hostile shard manifest covers EXACTLY the
/// `dart test --exclude-tags integration` enumeration.
///
/// The hostile-env shards select their files through the test-core
/// manifest (`scripts/test_shards.json`) via `scripts/shard_files.py`,
/// then run `dart test --exclude-tags integration` on the selection.
/// The coverage-union invariant: the union of the 4 hostile shard
/// selections, minus the integration-tagged files the tag filter drops,
/// is EXACTLY the set the old unsharded single job ran — no test
/// dropped, no test run twice, integration-tagged files still never run.
///
/// The documented equivalent proves it (assert_shard_manifest.py's
/// `--exclude-tag` form, gh-1199 AC1): the expected suite derives from
/// the SAME matcher the runtime selector uses, so
///
///     python3 scripts/assert_shard_manifest.py scripts/test_shards.json \
///         --shards 4 --exclude-tag integration
///
/// asserts union(selections) == (every `test/**/*_test.dart` file minus
/// `test/integration/**` minus files tagged `integration`) — the exact
/// `--exclude-tags integration` enumeration — pairwise disjoint
/// selections (each file runs in exactly ONE shard), and zero
/// integration-tagged files in any selection. Delegates the selection to
/// shard_files.py itself, so the assert can never drift from what CI
/// really runs. The fan-in job runs this assert on every real hostile
/// run (E4: drift fails loudly at CI before the duration gate reads any
/// shard data).
///
/// The negative fixtures (temp dirs, no checkout mutation) prove the
/// guard BITES — each failure class the ticket names fails loudly:
///   RED-a  shard-count drift (manifest re-split without the workflow)
///   RED-b  a file shared by two shards (runs twice)
///   RED-c  an excluded (host-locked golden) file leaking into a shard
/// plus the E1 runtime bin-pack probe: a NEW test file lands in exactly
/// one shard with no manifest edit.
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:path/path.dart' as p;

const repoRoot = '.';
const assertScript = 'scripts/assert_shard_manifest.py';
const shardFilesScript = 'scripts/shard_files.py';
const manifest = 'scripts/test_shards.json';
const shardCount = 4;

Future<ProcessResult> runPython(
  String script,
  List<String> args, {
  String? cwd,
}) async {
  final proc = await Process.run('python3', [
    script,
    ...args,
  ], workingDirectory: cwd);
  return proc;
}

/// A temp package root: `test/` files with a plain file, an
/// integration-tagged file and a host-locked `goldens/` file — the
/// three boundary classes the invariants talk about. `drop` omits one
/// of the plain files (the E4 rename fixture: the manifest still names
/// it, the disk does not).
Future<Directory> fixturePackage({String? extraFile, String? drop}) async {
  final dir = await Directory.systemTemp.createTemp('gh-2773-manifest-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final testDir = Directory(p.join(dir.path, 'test'))..createSync();
  File(p.join(testDir.path, 'a_test.dart')).writeAsStringSync('void main() {}');
  if (drop != 'b_test.dart') {
    File(p.join(testDir.path, 'b_test.dart')).writeAsStringSync('''
@Tags(['integration'])
import 'package:test/test.dart';

void main() {}
''');
  }
  Directory(p.join(testDir.path, 'goldens')).createSync();
  File(
    p.join(testDir.path, 'goldens', 'g_test.dart'),
  ).writeAsStringSync('void main() {}');
  if (extraFile != null) {
    File(p.join(testDir.path, extraFile)).writeAsStringSync('void main() {}');
  }
  return dir;
}

String writeManifest(Directory dir, List<List<String>> shards) {
  final file = File(p.join(dir.path, 'shards.json'));
  final body = shards
      .map((s) => '[${s.map((u) => '"$u"').join(', ')}]')
      .join(', ');
  file.writeAsStringSync('{"shards": [$body]}');
  return file.path;
}

void main() {
  test('AC2: the hostile shard manifest == the --exclude-tags integration '
      'enumeration (union, disjoint, no tagged leak)', () async {
    final proc = await runPython(assertScript, [
      manifest,
      '--shards',
      '$shardCount',
      '--exclude-tag',
      'integration',
    ]);
    expect(
      proc.exitCode,
      0,
      reason:
          'assert_shard_manifest.py failed — the hostile shard '
          'selections no longer cover exactly the enumeration the '
          'single job ran:\n${proc.stderr}',
    );
    expect(
      proc.stdout,
      contains('Shard manifest OK'),
      reason:
          'the OK line names the union size — the readable proof '
          'in the CI log',
    );
    expect(
      proc.stdout,
      contains('union='),
      reason: 'the summary prints the union == full-suite equality',
    );
  });

  test(
    'AC2: the manifest union carries every integration-TAGGED file '
    'outside test/integration/ (selected, then filtered at runtime)',
    () async {
      // The enumeration excludes integration-tagged files at RUN time; the
      // manifest still lists them (like the jsr trio in test-core) so the
      // --exclude-tags filter — not the manifest — owns the live boundary.
      // A tagged file outside test/integration/ that VANISHED from the
      // manifest would silently change who owns that boundary.
      final selection = <String>{};
      for (var i = 0; i < shardCount; i++) {
        final proc = await runPython(shardFilesScript, [manifest, '$i']);
        expect(proc.exitCode, 0, reason: proc.stderr as String);
        selection.addAll(
          (proc.stdout as String)
              .split('\n')
              .map((l) => l.trim())
              .where((l) => l.isNotEmpty),
        );
      }
      final taggedOutside = <String>[];
      for (final entity in Directory('test').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('_test.dart')) continue;
        final norm = entity.path.replaceAll('\\', '/');
        if (norm.contains('/integration/')) continue;
        final code = entity.readAsStringSync();
        final withoutComments = code
            .split('\n')
            .map((line) => line.replaceFirst(RegExp(r'//.*'), ''))
            .join('\n');
        // Same code-only scan semantics as shard_files.file_has_tag (a
        // doc comment mentioning @Tags must not phantom-tag a file),
        // without hand-rolled regex escapes.
        final hasIntegrationTag =
            withoutComments.contains('@Tags') &&
            (withoutComments.contains("'integration'") ||
                withoutComments.contains('"integration"'));
        if (hasIntegrationTag) {
          taggedOutside.add(norm);
        }
      }
      expect(
        taggedOutside,
        isNotEmpty,
        reason:
            'precondition: the suite HAS integration-tagged files '
            'outside test/integration/ — otherwise this probe pins '
            'nothing',
      );
      for (final tagged in taggedOutside) {
        expect(
          selection,
          contains(tagged),
          reason:
              '$tagged is tagged integration but is NOT in any hostile '
              'shard selection — the manifest owns part of the live '
              'boundary instead of the runtime --exclude-tags filter; '
              'keep tagged files IN the manifest (they are filtered at '
              'run time, exactly like test-core runs them)',
        );
      }
    },
  );

  group('the manifest assert BITES (negative fixtures, temp dirs)', () {
    test('RED-a: shard-count drift fails loudly (E4)', () async {
      final dir = await fixturePackage();
      final manifestPath = writeManifest(dir, [
        ['test/a_test.dart'],
        ['test/b_test.dart'],
      ]);
      final proc = await runPython(p.absolute(assertScript), [
        manifestPath,
        '--shards',
        '3',
      ], cwd: dir.path);
      expect(
        proc.exitCode,
        1,
        reason:
            'a manifest re-split to 2 shards while the workflow runs 3 '
            'must fail BEFORE any test runs — the CI leg passes '
            '--shards 4 against this manifest, so a re-split without '
            'the workflow change reds here (shard_files.py: no shard '
            'with index N):\n${proc.stderr}',
      );
    });

    test(
      'RED-b: a file in two shards fails (a test would run twice)',
      () async {
        final dir = await fixturePackage();
        final manifestPath = writeManifest(dir, [
          ['test/a_test.dart', 'test/b_test.dart'],
          ['test/b_test.dart'],
        ]);
        final proc = await runPython(p.absolute(assertScript), [
          manifestPath,
          '--shards',
          '2',
        ], cwd: dir.path);
        expect(
          proc.exitCode,
          1,
          reason:
              'the overlap must fail the assert — running the same '
              'test twice under the poisoned env doubles the leg\'s '
              'wall and hides real durations:\n${proc.stderr}',
        );
        expect((proc.stderr as String), contains('overlap'));
      },
    );

    test('RED-c: an excluded (host-locked golden) unit leaking into a '
        'shard fails', () async {
      final dir = await fixturePackage();
      final manifestPath = writeManifest(dir, [
        ['test/a_test.dart', 'test/goldens/g_test.dart'],
        ['test/b_test.dart'],
      ]);
      final proc = await runPython(p.absolute(assertScript), [
        manifestPath,
        '--shards',
        '2',
        '--exclude',
        'golden',
      ], cwd: dir.path);
      expect(
        proc.exitCode,
        1,
        reason:
            'the faui E4 class: a host-locked golden suite reaching a '
            'shard selection reds every hosted runner — the assert '
            'must catch the leak, not the runner:\n${proc.stderr}',
      );
      expect((proc.stderr as String), contains('leaked'));
    });
  });

  test('E1: a NEW test file bin-packs into exactly one hostile shard '
      '(no manifest edit)', () async {
    final dir = await fixturePackage(extraFile: 'c_new_test.dart');
    final manifestPath = writeManifest(dir, [
      ['test/a_test.dart'],
      ['test/b_test.dart'],
    ]);
    final perShard = <String, Set<String>>{};
    for (var i = 0; i < 2; i++) {
      final proc = await runPython(p.absolute(shardFilesScript), [
        manifestPath,
        '$i',
      ], cwd: dir.path);
      expect(proc.exitCode, 0, reason: proc.stderr as String);
      perShard['$i'] = (proc.stdout as String)
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toSet();
    }
    final carrying = perShard.entries
        .where((e) => e.value.contains('test/c_new_test.dart'))
        .map((e) => e.key)
        .toList();
    expect(
      carrying,
      hasLength(1),
      reason:
          'the new file must land in EXACTLY one shard — zero means it '
          'is silently skipped, two means it runs twice (shard_files.py '
          'bin-pack, issue #194 AC5 / gh-2773 E1)',
    );
    expect(
      perShard.values.expand((s) => s),
      containsAll(['test/a_test.dart', 'test/b_test.dart']),
    );
  });

  test('E4: a manifest unit missing from disk warns LOUDLY and the '
      'renamed file bin-packs (the suite never shrinks)', () async {
    final dir = await fixturePackage(
      extraFile: 'b_renamed_test.dart',
      drop: 'b_test.dart',
    );
    // Manifest still names b_test.dart; disk has b_renamed_test.dart.
    final manifestPath = writeManifest(dir, [
      ['test/a_test.dart', 'test/b_test.dart'],
      [],
    ]);
    // Shard 0 holds the manifest units (a + the ghost b) AND receives
    // the bin-packed rename — one call proves both behaviors.
    final proc = await runPython(p.absolute(shardFilesScript), [
      manifestPath,
      '0',
    ], cwd: dir.path);
    expect(proc.exitCode, 0);
    expect(
      proc.stderr,
      contains('shard unit not found: test/b_test.dart'),
      reason:
          'the drift is announced on stderr — the CI log carries '
          'the ghost unit name (the fan-in assert plus this warning are '
          'the E4 loudness; the rename itself must NEVER shrink the run)',
    );
    expect(
      proc.stdout,
      contains('test/b_renamed_test.dart'),
      reason:
          'the renamed file bin-packs into a shard this run — a '
          'manifest drift can never silently drop a test from the suite',
    );
  });
}
