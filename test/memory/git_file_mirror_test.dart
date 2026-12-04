@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_agent_harness/src/memory/git_mirror.dart';
import 'package:flutter_agent_harness/src/memory/memory_controller.dart';
import 'package:test/test.dart';

/// gh-2607 revision v1.1: the git file layer wired into the harness boot
/// seam — the package's `MemoryFileMirror` over the resolved project store
/// dir. AC8: a fresh checkout contains `.fah/memory/` notes as plain
/// content-addressed files and a runner leg sees them without any hosted
/// backend. AC12: two workspaces with divergent edits converge to
/// identical trees with exactly one live file per id. The root `.gitignore`
/// whitelist keeps the mirror tree trackable while the derived/local
/// machinery (store cache, offline queue, revisit reports) stays ignored.
void main() {
  late Directory workspace;
  late Directory workspaceB;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('fah_gitmirror_');
    workspaceB = await Directory.systemTemp.createTemp('fah_gitmirror_b_');
  });

  tearDown(() {
    // Sync deletes: the async recursive delete raced its own tree walk
    // once (PathNotFound on a child between list and unlink) — sync is
    // deterministic here.
    if (workspace.existsSync()) workspace.deleteSync(recursive: true);
    if (workspaceB.existsSync()) workspaceB.deleteSync(recursive: true);
  });

  Future<ProcessResult> git(Directory repo, List<String> args, {String? cwd}) =>
      Process.run('git', ['-C', cwd ?? repo.path, ...args]);

  /// A runner leg: a real io env rooted at the checkout + the controller
  /// wired with the same mirror binding the CLI boot uses.
  (MemoryController, MemoryGitMirrorIo) leg(
    Directory repo, {
    void Function(String message)? onDegrade,
  }) {
    final env = LocalExecutionEnv(cwd: repo.path);
    final mirror = MemoryGitMirrorIo(
      env: env,
      storeDir: '${repo.path}/.fah/memory',
      onDegrade: onDegrade,
    );
    return (
      MemoryController(
        env: env,
        projectRoot: repo.path,
        onDegrade: onDegrade,
        gitMirror: mirror,
      ),
      mirror,
    );
  }

  /// Git-level checkout of a leg's memory tree: init + commit everything
  /// (the whitelist must make the mirror tree trackable for this to work).
  Future<void> commitAll(Directory repo, String message) async {
    await git(repo, ['init', '-q']);
    await git(repo, ['symbolic-ref', 'HEAD', 'refs/heads/main']);
    await git(repo, ['add', '-A']);
    final result = await git(repo, [
      '-c',
      'user.name=T',
      '-c',
      'user.email=t@example.com',
      'commit',
      '-q',
      '-m',
      message,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
  }

  List<File> liveMirrorFiles(Directory repo, String entityDir) => Directory(
    '${repo.path}/.fah/memory/$entityDir',
  ).listSync().whereType<File>().toList();

  group('MemoryGitMirrorIo wiring (gh-2607 revision v1.1)', () {
    test('AC8: an add projects a content-addressed file; a fresh clone '
        'sees the note with no backend', () async {
      final (a, _) = leg(workspace);
      final entry = await a.add(text: 'the deploy note lives in gh-2607');
      // The mirror pass ran after the add: one content-addressed file per
      // note under the plural entity dir, one tombstone file for nothing
      // yet — and the store cache still holds its bare <id>.md form.
      final notes = liveMirrorFiles(workspace, 'notes');
      expect(notes, hasLength(1), reason: 'exactly one live mirror file');
      final mirrorName = notes.single.uri.pathSegments.last;
      expect(
        mirrorName,
        matches(RegExp('${RegExp.escape(entry.id)}_[0-9a-fA-F]{8}[.]md\$')),
        reason: 'content-addressed <id>_<fingerprint8>.md name (AC12)',
      );
      expect(
        File('${workspace.path}/.fah/memory/note/${entry.id}.md').existsSync(),
        isTrue,
        reason: 'the store cache keeps the store-canonical bare id layout',
      );

      await commitAll(workspace, 'leg A memory');

      // Leg B: a FRESH CHECKOUT (git clone) — no hosted backend anywhere.
      final clone =
          '${Directory.systemTemp.path}/fah_gitmirror_clone_'
          '${DateTime.now().microsecondsSinceEpoch}';
      final cloneResult = await git(workspace, [
        'clone',
        '-q',
        workspace.path,
        clone,
      ]);
      expect(cloneResult.exitCode, 0, reason: cloneResult.stderr.toString());
      final cloneDir = Directory(clone);
      addTearDown(() {
        if (cloneDir.existsSync()) cloneDir.delete(recursive: true);
      });

      final (b, _) = leg(cloneDir);
      final hits = await b.search('deploy note');
      expect(
        hits.map((e) => e.text),
        contains('the deploy note lives in gh-2607'),
        reason: 'boot import ran before the first use — AC8 with no backend',
      );
      final listed = await b.list(limit: 10);
      expect(listed.map((e) => e.id), contains(entry.id));
    });

    test('AC12: two clones, divergent edits, mirror passes in both orders '
        '→ identical trees, exactly one live file per id', () async {
      // Base: one shared note, committed.
      final (base, _) = leg(workspace);
      final shared = await base.add(text: 'shared durable fact');
      await commitAll(workspace, 'base memory');

      final cloneA = '${workspace.path}_a';
      final cloneB = '${workspace.path}_b';
      await git(workspace, ['clone', '-q', workspace.path, cloneA]);
      await git(workspace, ['clone', '-q', workspace.path, cloneB]);
      final dirA = Directory(cloneA);
      final dirB = Directory(cloneB);
      addTearDown(() {
        for (final d in [dirA, dirB]) {
          if (d.existsSync()) d.delete(recursive: true);
        }
      });

      // Divergence: A deletes the shared note and adds its own; B adds a
      // different note (and keeps a stale view of the shared one).
      final (a, _) = leg(dirA);
      await a.delete(shared.id);
      await a.add(text: 'workspace A divergent fact');
      await commitAll(dirA, 'A: delete shared + add own');

      final (b, _) = leg(dirB);
      await b.add(text: 'workspace B divergent fact');
      await commitAll(dirB, 'B: add own');

      // Mirror passes in BOTH orders: each clone imports the other's tree
      // (git merge/fetch), then re-projects — the convergence sweep must
      // leave both trees identical with exactly one live file per id.
      await git(dirB, ['fetch', '-q', dirA.path]);
      final mergeB = await git(dirB, [
        '-c',
        'user.name=T',
        '-c',
        'user.email=t@example.com',
        'merge',
        '-q',
        '--allow-unrelated-histories',
        'FETCH_HEAD',
        '-m',
        'merge A into B',
      ]);
      expect(mergeB.exitCode, 0, reason: mergeB.stderr.toString());
      final (_, mirrorB) = leg(dirB);
      await mirrorB.importFromGit();
      await mirrorB.projectToGit();

      await git(dirA, ['fetch', '-q', dirB.path]);
      final mergeA = await git(dirA, [
        '-c',
        'user.name=T',
        '-c',
        'user.email=t@example.com',
        'merge',
        '-q',
        '--allow-unrelated-histories',
        'FETCH_HEAD',
        '-m',
        'merge B into A',
      ]);
      expect(mergeA.exitCode, 0, reason: mergeA.stderr.toString());
      final (_, mirrorA) = leg(dirA);
      await mirrorA.importFromGit();
      await mirrorA.projectToGit();

      // Identical trees (content-addressed names make the diff byte-level).
      final diff = await git(dirA, [
        '--no-pager',
        'diff',
        '--no-index',
        '--stat',
        '${dirA.path}/.fah/memory/notes',
        '${dirB.path}/.fah/memory/notes',
      ]);
      expect(
        diff.stdout.toString().trim(),
        isEmpty,
        reason: 'AC12: both trees converge — ${diff.stdout} ${diff.stderr}',
      );

      // Exactly one live file per id: the deleted shared note is gone from
      // both trees (its tombstone file lives under deleted/), each
      // divergent note appears exactly once.
      for (final dir in [dirA, dirB]) {
        final names = liveMirrorFiles(
          dir,
          'notes',
        ).map((f) => f.uri.pathSegments.last).toList();
        expect(names.where((n) => n.startsWith('${shared.id}_')), isEmpty);
        final aNames = names.where((n) => n.endsWith('.md')).toList();
        expect(aNames, hasLength(2), reason: 'one file per live id in $dir');
        expect(aNames.toSet().length, aNames.length);
      }
    });

    test('the root .gitignore whitelist keeps the mirror tree trackable '
        'and the derived/local machinery ignored', () async {
      String? checkIgnore(String path) {
        final result = Process.runSync('git', [
          'check-ignore',
          '-q',
          path,
        ], workingDirectory: Directory.current.path);
        // exit 0 = ignored, 1 = not ignored, 128 = bad arguments.
        if (result.exitCode == 0) return path;
        return null;
      }

      final repoRoot = Directory.current.path;
      // The mirror tree is trackable (the whole point of revision v1.1).
      expect(
        checkIgnore('$repoRoot/.fah/memory/notes/n_0001_ab12cd34.md'),
        isNull,
        reason: 'content-addressed mirror notes must be committed',
      );
      expect(
        checkIgnore('$repoRoot/.fah/memory/deleted/n_0001_ab12cd34.md'),
        isNull,
        reason: 'tombstone files must be committed — deletion is real',
      );
      expect(
        checkIgnore('$repoRoot/.fah/memory/.gitignore'),
        isNull,
        reason: 'the store-internal ignore/merge rules travel with the tree',
      );
      // Derived + local-only machinery stays out of git.
      expect(
        checkIgnore('$repoRoot/.fah/memory/note/n_0001_ab12cd34.md'),
        isNotNull,
        reason: 'the write-through store cache is derived state',
      );
      expect(
        checkIgnore('$repoRoot/.fah/memory/sync/queue/1_x.json'),
        isNotNull,
        reason: 'the offline queue stays local (drains to the store)',
      );
      expect(
        checkIgnore('$repoRoot/.fah/memory/revisit/report-000001.md'),
        isNotNull,
        reason: 'revisit reports stay local',
      );
    });

    test(
      'a failing mirror degrades visibly and never breaks the tools',
      () async {
        final degrades = <String>[];
        final env = LocalExecutionEnv(cwd: workspace.path);
        final controller = MemoryController(
          env: env,
          projectRoot: workspace.path,
          onDegrade: degrades.add,
          gitMirror: _ThrowingMirror(),
        );
        final entry = await controller.add(text: 'survives the broken mirror');
        expect(
          entry.id,
          isNot('no-store'),
          reason: 'the add still lands in the local cache',
        );
        expect(
          degrades.join('\n'),
          contains('memory git mirror'),
          reason: 'the failure is a visible breadcrumb, never a silent drop',
        );
        final ids = (await controller.list(limit: 10)).map((e) => e.id);
        expect(ids, contains(entry.id));
      },
    );
  });
}

/// Test double: every hook throws — the controller must degrade, not throw.
final class _ThrowingMirror implements MemoryGitMirror {
  @override
  Future<void> importFromGit() async {
    throw StateError('simulated git layer failure');
  }

  @override
  Future<void> projectToGit() async {
    throw StateError('simulated git layer failure');
  }
}
