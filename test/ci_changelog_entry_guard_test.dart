// gh-2463 — CI changelog entries guard (`scripts/check_changelog_entry.py`).
//
// The changelog merge surface is per-entry files now. The guard pins the
// two structural rules of the new flow:
//   1. a PR must ADD at least one `changelog/entries/<issue-or-pr>-<slug>.md`
//      file — or carry the `no-changelog` label (pull_request events only;
//      without PR label context the requirement degrades to a ::warning::
//      so dispatch re-validations never false-red);
//   2. NO PR may hand-edit the generated CHANGELOG.md, the root
//      CHANGELOG_ARCHIVE.md, or changelog/archive/** (hard everywhere).
// Wiring in the ci.yml `static` job is pinned too, and the repo allow-list
// must carry the new `changelog/` root dir.
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

final _tmpRoot = Directory.systemTemp.createTempSync('changelog-entry-guard-');

late String _guard;

ProcessResult _run(List<String> args, String cwd) => Process.runSync(
  'python3',
  [_guard, ...args],
  workingDirectory: cwd,
  stdoutEncoding: utf8,
  stderrEncoding: utf8,
);

/// Fixture repo with an initial commit so diffs have a base.
String _repo(String name) {
  final dir = '${_tmpRoot.path}/$name';
  Directory(dir).createSync(recursive: true);
  void git(List<String> args) => Process.runSync(
    'git',
    ['-c', 'user.email=t@t', '-c', 'user.name=t', ...args],
    workingDirectory: dir,
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  git(['init', '-q', '-b', 'main']);
  File('$dir/CHANGELOG.md').writeAsStringSync('# Changelog\n');
  File('$dir/README.md').writeAsStringSync('# t\n');
  git(['add', '-A']);
  git(['commit', '-qm', 'init']);
  return dir;
}

void _commit(String dir, String msg) => Process.runSync('git', [
  '-c',
  'user.email=t@t',
  '-c',
  'user.name=t',
  'commit',
  '-qm',
  msg,
], workingDirectory: dir);

/// Regenerate CHANGELOG.md in the fixture repo FOR REAL (dart is on PATH in
/// the test environment) — the committed file equals the generator's output.
ProcessResult _regen(String dir) => Process.runSync(
  'dart',
  [File('scripts/gen_changelog.dart').absolute.path, '--write-changelog'],
  workingDirectory: dir,
  stdoutEncoding: utf8,
  stderrEncoding: utf8,
);

List<String> _prArgs({bool regenFlag = false, String labels = ''}) => [
  '--base',
  'HEAD~1',
  '--head',
  'HEAD',
  '--pr-context',
  'true',
  if (regenFlag) '--allow-changelog-regen',
  if (labels.isNotEmpty) ...['--labels', labels],
];

String _addEntry(String dir, String name) {
  final path = '$dir/changelog/entries/$name';
  File(path).parent.createSync(recursive: true);
  File(path).writeAsStringSync(
    '---\ntype: fix\nissue: ${name.split('-').first}\n---\n\n- bullet\n',
  );
  return path;
}

void main() {
  setUpAll(() {
    _guard = File('scripts/check_changelog_entry.py').absolute.path;
  });

  test('PR adding an entry file and nothing else → pass', () {
    final dir = _repo('entry-added');
    _addEntry(dir, '100-fix.md');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'feat: x');
    final r = _run([
      '--base',
      'HEAD~1',
      '--head',
      'HEAD',
      '--pr-context',
      'true',
    ], dir);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
  });

  test(
    'PR editing CHANGELOG.md directly (≠ regenerated) → ::error::, exit 1',
    () {
      final dir = _repo('changelog-edit');
      _addEntry(dir, '101-fix.md'); // has an entry, still forbidden
      File('$dir/CHANGELOG.md').writeAsStringSync('# hand edited\n');
      Process.runSync('git', ['add', '-A'], workingDirectory: dir);
      _commit(dir, 'edit');
      final r = _run([
        '--base',
        'HEAD~1',
        '--head',
        'HEAD',
        '--pr-context',
        'true',
      ], dir);
      expect(r.exitCode, 1);
      expect(r.stdout, contains('::error::'));
      expect(r.stdout, contains('CHANGELOG.md'));
    },
  );

  // gh-2894: a regenerated CHANGELOG.md is a global aggregation artifact of
  // changelog/entries/* — committing it on a feature branch goes stale after
  // EVERY sibling merge (updatePullRequestBranch folds the sibling's entry
  // file in cleanly, leaving CHANGELOG.md missing its bullet → gh-2463
  // rework loop, live on PR #2873 / run 52911279893). So the ordinary-PR
  // rule is a HARD BAN; only the changelog-regen escape hatch retains the
  // byte-equality verification.
  test('gh-2894 UT-1: generator-exact CHANGELOG.md on an ordinary PR (no '
      'changelog-regen allowance) → exit 1 + `git checkout origin/main -- '
      'CHANGELOG.md` hint', () {
    final dir = _repo('generator-rewrite');
    _addEntry(dir, '102-fix.md');
    final gen = _regen(dir);
    expect(gen.exitCode, 0, reason: gen.stderr);
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'chore: regenerate changelog');
    final r = _run(_prArgs(), dir);
    expect(r.exitCode, 1);
    expect(r.stdout, contains('::error::'));
    expect(r.stdout, contains('git checkout origin/main -- CHANGELOG.md'));
    // 🪶 review NIT (PRRT_kwDOTXdlLc7LAC4I): the hard-ban prose is the
    // user-facing surface — spell "committing" correctly. RED before the
    // script fix: the message printed "(commiting CHANGELOG.md ...".
    expect(r.stdout, contains('committing CHANGELOG.md'));
    expect(r.stdout, isNot(contains('commiting')));
  });

  // gh-2894 UT-2 (AC2 — the ticket's test matrix maps it here): a sibling
  // merge lands BELOW the PR — base gains changelog/entries/<sibling>.md,
  // so the repo's CHANGELOG.md no longer matches the union of entries —
  // while the PR itself adds ONLY its own entry. The hard ban must NOT
  // fire: the diff window carries no CHANGELOG.md change, and the union
  // staleness is base's problem (the release-time regen owns it).
  test('gh-2894 UT-2: base gains a sibling entry, head adds only its own '
      'entry (CHANGELOG.md untouched) → pass', () {
    final dir = _repo('sibling-entry-below');
    // BASE: the sibling PR's entry already merged on main (the "union"
    // change lives below the PR's diff window).
    _addEntry(dir, '900-sibling.md');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'feat: sibling entry merged on main');
    // HEAD (this PR): its own entry file and NOTHING else.
    _addEntry(dir, '2894-own.md');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'feat: own entry only');
    final r = _run(_prArgs(), dir);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
  });

  test('gh-2894 UT-4: --labels changelog-regen keeps the byte-equality hatch '
      '(generator-exact → pass)', () {
    final dir = _repo('regen-labeled');
    _addEntry(dir, '102-fix.md');
    final gen = _regen(dir);
    expect(gen.exitCode, 0, reason: gen.stderr);
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'chore: regenerate changelog');
    final r = _run(_prArgs(labels: 'changelog-regen'), dir);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
  });

  test('gh-2894 UT-4: --allow-changelog-regen flag keeps the hatch '
      '(generator-exact → pass)', () {
    final dir = _repo('regen-flag');
    _addEntry(dir, '102-fix.md');
    final gen = _regen(dir);
    expect(gen.exitCode, 0, reason: gen.stderr);
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'chore: regenerate changelog');
    final r = _run(_prArgs(regenFlag: true), dir);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
  });

  test('gh-2894 UT-4: HAND-edited CHANGELOG.md still fails WITH the '
      'changelog-regen label (byte-equality retained)', () {
    final dir = _repo('regen-hand-edit');
    _addEntry(dir, '102-fix.md');
    File('$dir/CHANGELOG.md').writeAsStringSync('# hand edited\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'edit');
    final r = _run(_prArgs(labels: 'changelog-regen'), dir);
    expect(r.exitCode, 1);
    expect(r.stdout, contains('::error::'));
    expect(r.stdout, contains('hand-edited'));
  });

  test('gh-2894 E3: push/dispatch arm (no PR-label context) degrades a touched '
      'CHANGELOG.md to byte-equality — a merged changelog-regen PR never '
      'false-reds its main push', () {
    final dir = _repo('regen-push');
    _addEntry(dir, '102-fix.md');
    final gen = _regen(dir);
    expect(gen.exitCode, 0, reason: gen.stderr);
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'chore: regenerate changelog');
    // No --pr-context (defaults false), no labels — like the push arm.
    final r = _run(['--base', 'HEAD~1', '--head', 'HEAD'], dir);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(r.stdout, contains('generator-made'));
  });

  test('gh-2894 E3: the push-arm degradation still fails a HAND-edited '
      'CHANGELOG.md (byte-equality kept everywhere)', () {
    final dir = _repo('regen-push-hand');
    _addEntry(dir, '102-fix.md');
    File('$dir/CHANGELOG.md').writeAsStringSync('# hand edited\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'edit');
    final r = _run(['--base', 'HEAD~1', '--head', 'HEAD'], dir);
    expect(r.exitCode, 1);
    expect(r.stdout, contains('::error::'));
  });

  test('gh-2894 E1: the no-changelog label never authorizes editing '
      'CHANGELOG.md → exit 1 + checkout hint', () {
    final dir = _repo('no-changelog-edit');
    File('$dir/CHANGELOG.md').writeAsStringSync('# hand edited\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'edit');
    final r = _run(_prArgs(labels: 'no-changelog'), dir);
    expect(r.exitCode, 1);
    expect(r.stdout, contains('git checkout origin/main -- CHANGELOG.md'));
  });

  test('gh-2894 UT-3: malformed entry frontmatter (CHANGELOG.md untouched) → '
      'exit 1 via the temp-dir generator dry-run', () {
    final dir = _repo('bad-entry');
    final path = '$dir/changelog/entries/2899-bad.md';
    File(path).parent.createSync(recursive: true);
    File(path).writeAsStringSync('---\ntype: bogus\nissue: 2899\n---\n\n- x\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'bad entry');
    final r = _run(_prArgs(), dir);
    expect(r.exitCode, 1);
    expect(r.stdout, contains('::error::'));
    expect(r.stdout, contains('2899-bad.md'));
  });

  test('gh-2894 E2: dart-less lint container → the dry-run degrades to '
      '::warning:: (entry-only PR still passes)', () {
    final dir = _repo('no-dart');
    final path = '$dir/changelog/entries/2898-bad.md';
    File(path).parent.createSync(recursive: true);
    File(path).writeAsStringSync('---\ntype: bogus\n---\n\n- x\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'bad entry');
    final r = Process.runSync(
      'python3',
      [_guard, '--base', 'HEAD~1', '--head', 'HEAD', '--pr-context', 'true'],
      workingDirectory: dir,
      environment: {'PATH': '/usr/bin:/bin'},
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(r.stdout, contains('::warning::'));
  });

  test('gh-2894 E2: the CHANGELOG.md hard ban enforces WITHOUT dart too', () {
    final dir = _repo('no-dart-ban');
    File('$dir/CHANGELOG.md').writeAsStringSync('# hand edited\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'edit');
    final r = Process.runSync(
      'python3',
      [_guard, '--base', 'HEAD~1', '--head', 'HEAD', '--pr-context', 'true'],
      workingDirectory: dir,
      environment: {'PATH': '/usr/bin:/bin'},
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(r.exitCode, 1);
    expect(r.stdout, contains('git checkout origin/main -- CHANGELOG.md'));
  });

  test('archive ADDITION passes (the migration/housekeeping path)', () {
    final dir = _repo('archive-add');
    _addEntry(dir, '103-fix.md');
    File(
      '$dir/changelog/archive/1.0.551.md',
    ).parent.createSync(recursive: true);
    File('$dir/changelog/archive/1.0.551.md').writeAsStringSync('## 1.0.551\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'archive add');
    final r = _run([
      '--base',
      'HEAD~1',
      '--head',
      'HEAD',
      '--pr-context',
      'true',
    ], dir);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
  });

  test('archive MODIFICATION (history rewrite) → exit 1', () {
    final dir = _repo('archive-edit');
    // An archive file that ALREADY EXISTS in the base commit.
    final archive = '$dir/changelog/archive/1.0.551.md';
    Directory(archive).parent.createSync(recursive: true);
    File(archive).writeAsStringSync('## 1.0.551\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'seed archive');
    File(archive).writeAsStringSync('## 1.0.551\n\n- tampered\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'rewrite history');
    final r = _run([
      '--base',
      'HEAD~1',
      '--head',
      'HEAD',
      '--pr-context',
      'true',
    ], dir);
    expect(r.exitCode, 1);
    expect(r.stdout, contains('::error::'));
    expect(r.stdout, contains('changelog/archive'));
  });

  test('CHANGELOG_ARCHIVE.md (root tail) modification → exit 1', () {
    final dir = _repo('root-archive-edit');
    final tail = '$dir/CHANGELOG_ARCHIVE.md';
    File(tail).writeAsStringSync('# archive tail\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'seed tail');
    File(tail).writeAsStringSync('# rewritten\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'rewrite tail');
    final r = _run([
      '--base',
      'HEAD~1',
      '--head',
      'HEAD',
      '--pr-context',
      'true',
    ], dir);
    expect(r.exitCode, 1);
    expect(r.stdout, contains('::error::'));
    expect(r.stdout, contains('CHANGELOG_ARCHIVE.md'));
  });

  test('no entry file and no label (pr context) → exit 1', () {
    final dir = _repo('no-entry');
    File('$dir/lib.dart').writeAsStringSync('void f() {}\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'code');
    final r = _run([
      '--base',
      'HEAD~1',
      '--head',
      'HEAD',
      '--pr-context',
      'true',
    ], dir);
    expect(r.exitCode, 1);
    expect(r.stdout, contains('::error::'));
    expect(r.stdout, contains('no-changelog'));
  });

  test('no-changelog label waives the entry requirement', () {
    final dir = _repo('labeled');
    File('$dir/lib.dart').writeAsStringSync('void f() {}\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'code');
    final r = _run([
      '--base',
      'HEAD~1',
      '--head',
      'HEAD',
      '--pr-context',
      'true',
      '--labels',
      'no-changelog,ci',
    ], dir);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
  });

  test('an unrelated label does NOT waive the requirement', () {
    final dir = _repo('wrong-label');
    File('$dir/lib.dart').writeAsStringSync('void f() {}\n');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'code');
    final r = _run([
      '--base',
      'HEAD~1',
      '--head',
      'HEAD',
      '--pr-context',
      'true',
      '--labels',
      'some-other-label',
    ], dir);
    expect(r.exitCode, 1);
  });

  test(
    'no entry and NO pr-context (dispatch/push arm) → ::warning::, exit 0',
    () {
      final dir = _repo('dispatch');
      File('$dir/lib.dart').writeAsStringSync('void f() {}\n');
      Process.runSync('git', ['add', '-A'], workingDirectory: dir);
      _commit(dir, 'code');
      final r = _run(['--base', 'HEAD~1', '--head', 'HEAD'], dir);
      expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
      expect(r.stdout, contains('::warning::'));
    },
  );

  test('empty diff (already-merged push) → pass', () {
    final dir = _repo('empty-diff');
    final r = _run([
      '--base',
      'HEAD',
      '--head',
      'HEAD',
      '--pr-context',
      'true',
    ], dir);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
  });

  test('added-but-deleted entry net change still counts as added', () {
    // A PR that adds an entry file and ALSO deletes a DIFFERENT entry file
    // (housekeeping of its own consumed entry) satisfies the requirement.
    final dir = _repo('housekeeping');
    _addEntry(dir, '200-keep.md');
    _addEntry(dir, '190-consumed.md');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'entries');
    File('$dir/changelog/entries/190-consumed.md').deleteSync();
    _addEntry(dir, '210-new.md');
    Process.runSync('git', ['add', '-A'], workingDirectory: dir);
    _commit(dir, 'housekeep');
    final r = _run([
      '--base',
      'HEAD~1',
      '--head',
      'HEAD',
      '--pr-context',
      'true',
    ], dir);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
  });

  test('ci.yml static job wires the guard (self-test + real run)', () {
    final wf = File('.github/workflows/ci.yml').readAsStringSync();
    expect(wf, contains('scripts/check_changelog_entry.py --self-test'));
    expect(wf, contains('python3 scripts/check_changelog_entry.py'));
    // gh-2894 REG-1: PR labels ride the event so the changelog-regen
    // escape hatch and the no-changelog waiver work on pull_request runs.
    expect(wf, contains('CHANGELOG_LABELS'));
    expect(wf, contains('join(github.event.pull_request.labels.*.name'));
  });

  // gh-2463 review thread 2 (IMPORTANT): `--validate` is the documented
  // "CI lint" (docs/agents/commits-releases.md, generator header) — the
  // static job must actually run it, or a malformed entry lands green and
  // reds the release train at cut time. Gated on the entries dir existing:
  // the post-release housekeeping arm legitimately has none (git drops an
  // emptied dir), same fail-safe direction as release_notes.sh preference
  // 1b (`[ -d changelog/entries ]`).
  test(
    'ci.yml static job wires `gen_changelog.dart --validate` as the lint',
    () {
      final wf = File('.github/workflows/ci.yml').readAsStringSync();
      expect(wf, contains('dart scripts/gen_changelog.dart --validate'));
      expect(wf, contains('[ -d changelog/entries ]'));
    },
  );

  // gh-2894 REG-1: the docs must carry the entry-only rule and must NOT
  // instruct feature PRs to run --write-changelog / commit CHANGELOG.md.
  test('docs/agents/commits-releases.md documents the entry-only rule', () {
    final docs = File('docs/agents/commits-releases.md').readAsStringSync();
    expect(docs, contains('changelog-regen'));
    expect(docs, contains('NEVER run `--write-changelog`'));
    expect(docs, contains('git checkout origin/main -- CHANGELOG.md'));
  });

  test('the real repo passes the guard (allow-list carries changelog/)', () {
    final r = Process.runSync(
      'python3',
      [File('scripts/check_root_allowlist.py').absolute.path],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
  });
}
