// gh-2830 — T5: the tag-train guards (AC4 + the R1 class).
//
// Verified RCA (2026-12-25): v1.0.909 was minted while v1.0.908's train
// on the SAME sha (26946bbf) was already red — two full trains on one
// red tree. The mint vectors are (a) auto_release.sh's own cut and
// (b) scripts/release_tag_mint.sh (the child pre-stager's annotated-tag
// mint pushed so the train fires). This file pins:
//   AC4  auto_release refuses to cut a new tag while the latest tag's
//        train is red or in flight on the SAME sha (exit 0 + loud
//        notice; the tag list stays at ONE tag);
//   R1-class  a stale LOCAL tag (fetch --tags never force-updates an
//        existing local tag) makes `rev-list last_tag..origin/main`
//        count phantom commits and re-cut a tag on the same remote sha —
//        auto_release reconciles the local tag against its remote peel
//        before any decision;
//   AC4  a red train on an OLDER sha does NOT block a new tag on a NEWER
//        sha (recovery path; the new sha gets its own verdict from its
//        own train's gate);
//   mint release_tag_mint.sh refuses the mint under the same condition
//        (same-sha latest tag + red/in-flight train) — exit non-zero,
//        NO push, the caller's draft is never created.
//
// Behavioral coverage: bare-origin fixture repos + PATH-stubbed gh
// (release_flow_race_test.dart style; git resolves to the real binary).
import 'dart:io';

import 'package:test/test.dart';

final _root = Directory.systemTemp.createTempSync('ci-2830-train-');

final _realGit = _resolveRealGit();

String _resolveRealGit() {
  for (final dir in (Platform.environment['PATH'] ?? '').split(':')) {
    if (dir.isEmpty) continue;
    final cand = '$dir/git';
    if (!File(cand).existsSync()) continue;
    final resolved = File(cand).resolveSymbolicLinksSync();
    if (resolved.endsWith('git-push-guard.sh')) continue;
    return resolved;
  }
  return '/usr/bin/git';
}

void _git(
  List<String> args, {
  String? cwd,
  Map<String, String> env = const {},
}) {
  final r = Process.runSync(
    _realGit,
    args,
    workingDirectory: cwd,
    environment: env,
  );
  if (r.exitCode != 0) fail('fixture git $args failed: ${r.stderr}');
}

String _gitOut(List<String> args, {String? cwd}) {
  final r = Process.runSync(_realGit, args, workingDirectory: cwd);
  if (r.exitCode != 0) fail('fixture git $args failed: ${r.stderr}');
  return r.stdout.toString().trim();
}

class AutoRelease {
  final String dir;
  final String bin;
  final String stubDir;
  final String job;
  late String exitCode;
  late String output;
  AutoRelease(this.dir, this.bin, this.stubDir, this.job);

  /// runs.json rows: [{status, conclusion, event}]
  void seedRuns(String branch, List<Map<String, String?>> rows) {
    final buf = StringBuffer();
    for (final r in rows) {
      final c = r['conclusion'];
      buf.writeln(
        '{"status": "${r['status']}", "conclusion": ${c == null ? 'null' : '"$c"'}, "event": "${r['event'] ?? 'push'}"}',
      );
    }
    File('$stubDir/runs-$branch.json').writeAsStringSync(buf.toString());
  }
}

/// bare origin + job clone; [staleLocalTag] plants the R1 class (the
/// local v1.0.908 points at the OLD main commit, the remote's at HEAD).
AutoRelease _fixture(
  String name, {
  bool staleLocalTag = false,
  bool mainMoved = false,
  bool freshTag = false,
}) {
  final dir = Directory('${_root.path}/$name')..createSync(recursive: true);
  final origin = '${dir.path}/origin.git';
  final seed = '${dir.path}/seed';
  final job = '${dir.path}/job';
  final bin = Directory('${dir.path}/bin')..createSync();
  final stubDir = dir.path;
  Directory(bin.path).createSync(recursive: true);

  _git(['init', '-q', '--bare', '-b', 'main', origin], cwd: dir.path);
  _git(['clone', '-q', origin, seed], cwd: dir.path);
  _git(['config', 'user.email', 't@t'], cwd: seed);
  _git(['config', 'user.name', 't'], cwd: seed);
  File(
    '$seed/pubspec.yaml',
  ).writeAsStringSync('name: demo\nversion: 0.0.0-dev\n');
  _git(['add', '-A'], cwd: seed);
  _git(['commit', '-q', '-m', 'one'], cwd: seed);
  final oldSha = _gitOut(['rev-parse', 'HEAD'], cwd: seed);
  // The last tag, dated 3h ago (the 2h coalesce never masks the guards).
  final old = freshTag
      ? DateTime.now().toUtc()
      : DateTime.now().toUtc().subtract(const Duration(hours: 3));
  final stamp = old.toIso8601String().replaceAll(RegExp(r'\.\d+Z$'), 'Z');
  _git(
    [
      '-c',
      'user.name=t',
      '-c',
      'user.email=t@t',
      'tag',
      '-a',
      'v1.0.908',
      '-m',
      'Release v1.0.908',
    ],
    cwd: seed,
    env: {'GIT_COMMITTER_DATE': stamp},
  );
  if (mainMoved) {
    File('$seed/second.txt').writeAsStringSync('two\n');
    _git(['add', '-A'], cwd: seed);
    _git(['commit', '-q', '-m', 'two'], cwd: seed);
  }
  _git(['push', '-q', 'origin', 'main', 'refs/tags/v1.0.908'], cwd: seed);

  // The job clone: a release-job checkout (full history, blobless).
  _git(['clone', '-q', origin, job], cwd: dir.path);
  if (staleLocalTag) {
    // Reset the LOCAL tag to the pre-move commit (fetch --tags never
    // force-updates an existing local tag) while the REMOTE tag and main
    // sit at the new commit.
    // ANNOTATED re-tag at the old commit: a lightweight re-tag diverges
    // the tag OBJECT from the remote's annotated object, which is a
    // different (fetch-clobber) class from the stale-commit class this
    // arm plants.
    _git([
      '-c',
      'user.name=t',
      '-c',
      'user.email=t@t',
      'tag',
      '-f',
      '-a',
      'v1.0.908',
      '-m',
      'stale local',
      oldSha,
    ], cwd: job);
  }

  File('${bin.path}/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
{ printf 'gh'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "$GH_STUB_DIR/gh.log"
jq_expr=""; prev=""
for arg in "$@"; do [ "$prev" = "--jq" ] && jq_expr="$arg"; prev="$arg"; done
if [ -f "$GH_STUB_DIR/api-fail" ]; then
  echo "gh: API failure (fixture)" >&2
  exit 1
fi
case "$1 $2" in
  "run list"*)
    branch=""
    while [ $# -gt 0 ]; do
      case "$1" in --branch) branch="$2"; shift 2 ;; *) shift ;; esac
    done
    f="$GH_STUB_DIR/runs-${branch:-default}.json"
    if [ -f "$f" ]; then jq -sr "${jq_expr:-.}" < "$f" 2>/dev/null; else echo '[]'; fi
    exit 0 ;;
  "api "*)
    for arg in "$@"; do
      case "$arg" in
        *check-runs*) echo '[]'; exit 0 ;;
      esac
    done
    echo '[]'; exit 0 ;;
esac
echo "gh: unexpected invocation: $*" >&2
exit 1
''');
  Process.runSync('chmod', ['+x', '${bin.path}/gh']);
  return AutoRelease(dir.path, bin.path, stubDir, job);
}

void _runAuto(AutoRelease f, {bool dryRun = false}) {
  final r = Process.runSync(
    'bash',
    ['${Directory.current.path}/scripts/auto_release.sh'],
    workingDirectory: f.job,
    environment: {
      'PATH': '${f.job}/../bin:${Platform.environment['PATH'] ?? ''}',
      'FA_REAL_GIT': _realGit,
      'GITHUB_REPOSITORY': 'OWNER/REPO',
      'GH_TOKEN': 'stub-token',
      'GH_STUB_DIR': f.stubDir,
      if (dryRun) 'RELEASE_DRY_RUN': '1',
    },
  );
  f.exitCode = '${r.exitCode}';
  f.output = '${r.stdout}\n${r.stderr}';
}

bool _tagExists(AutoRelease f, String tag) {
  final r = Process.runSync(_realGit, [
    'tag',
    '--list',
    tag,
  ], workingDirectory: f.job);
  return r.stdout.toString().trim().isNotEmpty;
}

void main() {
  test(
    'AC4: the latest tag train RED on the same sha ⇒ no second tag, exit 0 + notice',
    () {
      final f = _fixture('red-same-sha');
      f.seedRuns('v1.0.908', [
        {'status': 'completed', 'conclusion': 'failure', 'event': 'push'},
      ]);
      _runAuto(f);
      expect(f.exitCode, '0', reason: f.output);
      expect(_tagExists(f, 'v1.0.909'), isFalse, reason: 'one tag per sha');
      expect(f.output, contains('gh-2830'));
      expect(f.output, contains('RED'));
    },
  );

  test(
    'AC4: the latest tag train IN FLIGHT on the same sha ⇒ no second tag, exit 0 + notice',
    () {
      final f = _fixture('inflight-same-sha');
      f.seedRuns('v1.0.908', [
        {'status': 'in_progress', 'conclusion': null, 'event': 'push'},
      ]);
      _runAuto(f);
      expect(f.exitCode, '0', reason: f.output);
      expect(_tagExists(f, 'v1.0.909'), isFalse);
      expect(f.output, contains('IN FLIGHT'));
    },
  );

  test('queued train counts as in flight too', () {
    final f = _fixture('queued-same-sha');
    f.seedRuns('v1.0.908', [
      {'status': 'queued', 'conclusion': null, 'event': 'push'},
    ]);
    _runAuto(f);
    expect(f.exitCode, '0', reason: f.output);
    expect(_tagExists(f, 'v1.0.909'), isFalse);
    expect(f.output, contains('IN FLIGHT'));
  });

  test(
    'the verdict/tr train probe failing (API error) fails closed: refuse + warning',
    () {
      final f = _fixture('api-fail');
      File('${f.stubDir}/api-fail').writeAsStringSync('1');
      _runAuto(f);
      expect(f.exitCode, '0', reason: f.output);
      expect(_tagExists(f, 'v1.0.909'), isFalse);
      expect(f.output, contains('::warning::'));
    },
  );

  test(
    'GREEN train on the same sha ⇒ the plain nothing-new skip (unchanged)',
    () {
      final f = _fixture('green-same-sha');
      f.seedRuns('v1.0.908', [
        {'status': 'completed', 'conclusion': 'success', 'event': 'push'},
      ]);
      _runAuto(f);
      expect(f.exitCode, '0', reason: f.output);
      expect(_tagExists(f, 'v1.0.909'), isFalse);
      expect(f.output, contains('nothing new since v1.0.908'));
    },
  );

  test(
    'no run at all for the last tag ⇒ nothing-new skip (fail-open for the skip)',
    () {
      final f = _fixture('no-run');
      _runAuto(f);
      expect(f.exitCode, '0', reason: f.output);
      expect(_tagExists(f, 'v1.0.909'), isFalse);
      expect(f.output, contains('nothing new since v1.0.908'));
    },
  );

  test(
    'RED train on an OLDER sha + main moved ⇒ the cut proceeds (recovery path)',
    () {
      final f = _fixture('red-old-sha-recovery', mainMoved: true);
      f.seedRuns('v1.0.908', [
        {'status': 'completed', 'conclusion': 'failure', 'event': 'push'},
      ]);
      _runAuto(f);
      expect(f.exitCode, '0', reason: f.output);
      expect(
        _tagExists(f, 'v1.0.909'),
        isTrue,
        reason:
            'a new sha gets its own train; the old red sha is not blocking forever',
      );
      final pushed = Process.runSync(_realGit, [
        'ls-remote',
        'origin',
        'refs/tags/v1.0.909',
      ], workingDirectory: f.job);
      expect(pushed.stdout.toString(), contains('refs/tags/v1.0.909'));
    },
  );

  test(
    'R1 class: a stale LOCAL tag is reconciled against the remote peel ⇒ no duplicate tag',
    () {
      final f = _fixture('stale-local-tag', staleLocalTag: true);
      f.seedRuns('v1.0.908', [
        {'status': 'completed', 'conclusion': 'failure', 'event': 'push'},
      ]);
      _runAuto(f);
      expect(f.exitCode, '0', reason: f.output);
      expect(
        _tagExists(f, 'v1.0.909'),
        isFalse,
        reason:
            'the R1 duplicate: stale local tag counted phantom pending commits',
      );
      // The local tag now dereferences the REMOTE commit (reconciled).
      final local = _gitOut(['rev-parse', 'v1.0.908^{commit}'], cwd: f.job);
      final remote = Process.runSync(_realGit, [
        'ls-remote',
        'origin',
        'refs/tags/v1.0.908^{}',
      ], workingDirectory: f.job);
      expect(local, remote.stdout.toString().trim().split('\t').first);
      expect(f.output, contains('gh-2830'));
    },
  );

  test(
    'the 2h coalesce still applies when main moved and the tag is fresh',
    () {
      // FRESH remote tag (<2h old) + moved main — the coalesce fires
      // before anything else, unchanged by the guards. (The freshness is
      // seeded on the REMOTE tag: a job-side `-f` re-tag would diverge the
      // local tag object and trip the fetch-clobber class instead.)
      final f = _fixture('coalesce-fresh', mainMoved: true, freshTag: true);
      _runAuto(f);
      expect(f.exitCode, '0', reason: f.output);
      expect(_tagExists(f, 'v1.0.909'), isFalse, reason: f.output);
      expect(f.output, contains('coalesced'));
    },
  );

  test(
    'dry-run still consults the guard: red same-sha train ⇒ would-refuse, no tag',
    () {
      final f = _fixture('dry-run-red');
      f.seedRuns('v1.0.908', [
        {'status': 'completed', 'conclusion': 'failure', 'event': 'push'},
      ]);
      _runAuto(f, dryRun: true);
      expect(f.exitCode, '0', reason: f.output);
      expect(f.output, contains('gh-2830'));
      expect(_tagExists(f, 'v1.0.909'), isFalse);
    },
  );

  test(
    'release_tag_mint.sh: red/in-flight same-sha train ⇒ REFUSES the mint, no push',
    () {
      final f = _fixture('mint-red');
      f.seedRuns('v1.0.908', [
        {'status': 'in_progress', 'conclusion': null, 'event': 'push'},
      ]);
      final r = Process.runSync(
        'bash',
        ['${Directory.current.path}/scripts/release_tag_mint.sh', 'v1.0.909'],
        workingDirectory: f.job,
        environment: {
          'PATH': '${f.dir}/bin:${Platform.environment['PATH'] ?? ''}',
          'FA_REAL_GIT': _realGit,
          'GITHUB_REPOSITORY': 'OWNER/REPO',
          'GITHUB_RUN_ID': '123',
          'GITHUB_JOB': 'mint-test',
          'GITHUB_SHA': _gitOut(['rev-parse', 'HEAD'], cwd: f.job),
          'GH_TOKEN': 'stub-token',
          'GH_STUB_DIR': f.stubDir,
          'RELEASE_TRAIN_VERIFY_TRIES': '1',
          'RELEASE_TRAIN_VERIFY_SLEEP': '1',
        },
      );
      expect(r.exitCode, isNot(0), reason: '${r.stdout}${r.stderr}');
      expect('${r.stdout}${r.stderr}', contains('gh-2830'));
      expect(
        File('${f.stubDir}/gh.log').readAsStringSync(),
        contains('run list'),
        reason: 'the guard consulted the train state',
      );
      final pushed = Process.runSync(_realGit, [
        'ls-remote',
        'origin',
        'refs/tags/v1.0.909',
      ], workingDirectory: f.job);
      expect(
        pushed.stdout.toString().trim(),
        isEmpty,
        reason: 'NO tag was minted',
      );
    },
  );
}
