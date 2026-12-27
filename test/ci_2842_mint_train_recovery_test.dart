// gh-2842 — the mint's RED-train refusal must EXECUTE its own prescription.
//
// Verified RCA (2026-12-27, the v1.0.914 incident): the fa-m5 hdiutil wedge
// (gh-2841) redded v1.0.914's tag train via the gh-2718 macOS-app-set gate —
// a terminal-by-design redness (a published release is immutable for fa-*
// assets; "the next tag train re-ships the set"). `release_tag_mint.sh`
// refused the same-sha v1.0.915 mint fail-closed (AC4/E5 — correct) and its
// error message PRESCRIBES the recovery: "a rerun of the failed run". No
// automation executed it, so every daily leg re-failed at the refusal
// (gh-2842 testflight + gh-2843 cli, same day) — a publishing deadlock on a
// quiet main. The rerun converges GREEN without the wedged Mac: re-running
// the failed jobs makes macos-app probe the PUBLISHED release →
// `published-immutable` (rc 0) → macos-app-gate passes ("not this train's
// miss").
//
// This file pins the recovery at the mint site (the same
// `gh run rerun --failed` + bounded-watch pattern the pubdev leg automates in
// scripts/verify_pubdev_release.sh):
//   (a) RED train + the rerun converges green ⇒ the mint PROCEEDS (the
//       refusal condition dissolved — the tree is judged);
//   (b) RED train + the rerun still red ⇒ the refusal stands, naming the
//       attempted recovery (fail-closed preserved, AC4 intact);
//   (c) a rejected rerun (permissions / already rerunning) ⇒ the unchanged
//       refusal;
//   (d) IN-FLIGHT train ⇒ the unchanged refusal with NO rerun attempt —
//       nothing is ever cancelled or raced (gh-1903).
//
// Behavioral coverage: bare-origin fixture repos + PATH-stubbed gh/git
// (ci_2830_tag_train_gate_test.dart style; git resolves to the real binary).
import 'dart:io';

import 'package:test/test.dart';

final _root = Directory.systemTemp.createTempSync('ci-2842-recovery-');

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

class MintFixture {
  final String dir;
  final String job;
  final String stubDir;
  late String exitCode;
  late String output;
  MintFixture(this.dir, this.job, this.stubDir);

  List<String> get ghLog => File('$stubDir/gh.log').existsSync()
      ? File('$stubDir/gh.log')
            .readAsLinesSync()
            .where((l) => l.isNotEmpty)
            .toList()
      : <String>[];

  List<String> get pushes => File('$stubDir/push.log').existsSync()
      ? File('$stubDir/push.log')
            .readAsLinesSync()
            .where((l) => l.isNotEmpty)
            .toList()
      : <String>[];

  bool tagExists(String tag) =>
      _gitOut(['tag', '--list', tag], cwd: job).isNotEmpty;

  /// Queue the `gh run list --branch <branch>` answers in call order; the
  /// last file repeats for further calls.
  void queueRunLists(String branch, List<String> jsonArrays) {
    final listDir = Directory('$stubDir/list')..createSync(recursive: true);
    for (var i = 0; i < jsonArrays.length; i++) {
      File('${listDir.path}/$branch-${i + 1}.json')
          .writeAsStringSync(jsonArrays[i]);
    }
  }

  void setRerunView(String status, String conclusion) {
    File('$stubDir/view.json').writeAsStringSync(
      '{"status": "$status", "conclusion": "$conclusion"}',
    );
  }

  void rejectRerun() => File('$stubDir/rerun-reject').writeAsStringSync('1');
}

MintFixture _fixture(String name) {
  final dir = Directory('${_root.path}/$name')..createSync(recursive: true);
  final origin = '${dir.path}/origin.git';
  final seed = '${dir.path}/seed';
  final job = '${dir.path}/job';
  final bin = Directory('${dir.path}/bin')..createSync();

  _git(['init', '-q', '--bare', '-b', 'main', origin], cwd: dir.path);
  _git(['clone', '-q', origin, seed], cwd: dir.path);
  _git(['config', 'user.email', 't@t'], cwd: seed);
  _git(['config', 'user.name', 't'], cwd: seed);
  File('$seed/pubspec.yaml').writeAsStringSync('name: demo\nversion: 0.0.0-dev\n');
  _git(['add', '-A'], cwd: seed);
  _git(['commit', '-q', '-m', 'one'], cwd: seed);
  _git([
    '-c',
    'user.name=t',
    '-c',
    'user.email=t@t',
    'tag',
    '-a',
    'v1.0.908',
    '-m',
    'Release v1.0.908',
  ], cwd: seed);
  _git(['push', '-q', 'origin', 'main', 'refs/tags/v1.0.908'], cwd: seed);
  _git(['clone', '-q', origin, job], cwd: dir.path);

  // The gh stub: sequenceable `run list` per branch, a `run view` state for
  // the recovery watch, and a `run rerun` that succeeds unless rejected.
  File('${bin.path}/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
{ printf 'gh'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "$GH_STUB_DIR/gh.log"
jq_expr=""; prev=""
for arg in "$@"; do [ "$prev" = "--jq" ] && jq_expr="$arg"; prev="$arg"; done
case "$1 $2" in
  "run list"*)
    branch=""
    while [ $# -gt 0 ]; do
      case "$1" in --branch) branch="$2"; shift 2 ;; *) shift ;; esac
    done
    n=$(cat "$GH_STUB_DIR/list/.n-${branch:-default}" 2>/dev/null || echo 0)
    next=$((n + 1))
    f="$GH_STUB_DIR/list/${branch:-default}-$next.json"
    [ -f "$f" ] || { next=$n; f="$GH_STUB_DIR/list/${branch:-default}-$next.json"; }
    [ -f "$f" ] || f="$GH_STUB_DIR/list/${branch:-default}-1.json"
    if [ -f "$f" ]; then
      echo "$next" > "$GH_STUB_DIR/list/.n-${branch:-default}"
      jq -r "${jq_expr:-.}" < "$f" 2>/dev/null
    else
      echo '[]'
    fi
    exit 0 ;;
  "run rerun"*)
    if [ -f "$GH_STUB_DIR/rerun-reject" ]; then
      echo "gh: rerun rejected (fixture)" >&2
      exit 1
    fi
    exit 0 ;;
  "run view"*)
    [ -f "$GH_STUB_DIR/view.json" ] && cat "$GH_STUB_DIR/view.json"
    exit 0 ;;
  "api "*) echo '[]'; exit 0 ;;
esac
echo "gh: unexpected invocation: $*" >&2
exit 1
''');
  // The git shim: capture the token-URL push (no network in fixtures), exec
  // the real git for everything else (release_mint_test_support.dart shape).
  File('${bin.path}/git').writeAsStringSync(
    '#!/usr/bin/env bash\n'
    'if [ "\$1" = "push" ]; then\n'
    '  case "\$2" in\n'
    '    https://*) echo "\$*" >> "\$GH_STUB_DIR/push.log"; exit 0 ;;\n'
    '  esac\n'
    'fi\n'
    'exec "\$FA_REAL_GIT" "\$@"\n',
  );
  Process.runSync('chmod', ['+x', '${bin.path}/gh']);
  Process.runSync('chmod', ['+x', '${bin.path}/git']);
  return MintFixture(dir.path, job, dir.path);
}

MintFixture _runMint(MintFixture f) {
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
      'RELEASE_TRAIN_VERIFY_SLEEP': '0.1',
      'RELEASE_TRAIN_RECOVERY_TRIES': '2',
      'RELEASE_TRAIN_RECOVERY_SLEEP': '0.1',
    },
  );
  f.exitCode = '${r.exitCode}';
  f.output = '${r.stdout}\n${r.stderr}';
  return f;
}

void main() {
  test(
    'gh-2842: RED same-sha train + the prescribed rerun converges green ⇒ the mint proceeds',
    () {
      final f = _fixture('red-recovers');
      f.queueRunLists('v1.0.908', [
        // First probe (the mint guard): the train is RED.
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
        // Re-probe after the recovery: the rerun made it GREEN.
        '[{"status":"completed","conclusion":"success","event":"push","databaseId":424242}]',
      ]);
      // The watch sees the rerun concluded green immediately.
      f.setRerunView('completed', 'success');
      // The NEW tag's train verification must see its run row (Guard 2).
      f.queueRunLists('v1.0.909', [
        '[{"status":"completed","conclusion":"success","event":"push","databaseId":500}]',
      ]);
      _runMint(f);
      expect(
        f.exitCode,
        '0',
        reason:
            'the recovery dissolved the RED refusal — mint proceeds: ${f.output}',
      );
      expect(
        f.ghLog.join('\n'),
        contains('run rerun 424242'),
        reason: 'the prescribed recovery (gh run rerun --failed) was armed',
      );
      expect(f.output, contains('gh-2842'));
      expect(f.output, contains('recovered'));
      expect(
        f.tagExists('v1.0.909'),
        isTrue,
        reason: 'the same-sha mint went through after the train recovered',
      );
      expect(f.pushes.join('\n'), contains('refs/tags/v1.0.909'));
    },
  );

  test(
    'gh-2842: RED same-sha train + the rerun stays red ⇒ the refusal stands, naming the recovery',
    () {
      final f = _fixture('red-stays-red');
      f.queueRunLists('v1.0.908', [
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
      ]);
      f.setRerunView('completed', 'failure');
      _runMint(f);
      expect(f.exitCode, isNot('0'), reason: f.output);
      expect(f.ghLog.join('\n'), contains('run rerun 424242'));
      expect(f.output, contains('gh-2830'));
      expect(f.output, contains('refusing to mint'));
      expect(f.output, contains('rerun concluded failure'));
      expect(f.tagExists('v1.0.909'), isFalse, reason: 'never a second tag');
      expect(f.pushes, isEmpty, reason: 'NO push on a still-red train');
    },
  );

  test(
    'gh-2842: a rejected rerun (permissions / already rerunning) ⇒ the unchanged refusal',
    () {
      final f = _fixture('rerun-rejected');
      f.queueRunLists('v1.0.908', [
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
      ]);
      f.rejectRerun();
      _runMint(f);
      expect(f.exitCode, isNot('0'), reason: f.output);
      expect(f.output, contains('gh-2830'));
      expect(f.output, contains('refusing to mint'));
      expect(f.tagExists('v1.0.909'), isFalse);
      expect(f.pushes, isEmpty);
    },
  );

  test(
    'gh-2842: IN-FLIGHT same-sha train ⇒ the unchanged refusal with NO rerun attempt (gh-1903)',
    () {
      final f = _fixture('inflight-no-recovery');
      f.queueRunLists('v1.0.908', [
        '[{"status":"in_progress","conclusion":null,"event":"push","databaseId":424242}]',
      ]);
      _runMint(f);
      expect(f.exitCode, isNot('0'), reason: f.output);
      expect(f.output, contains('IN FLIGHT'));
      expect(
        f.ghLog.join('\n'),
        isNot(contains('run rerun')),
        reason: 'an in-flight train is never raced or cancelled (gh-1903)',
      );
      expect(f.tagExists('v1.0.909'), isFalse);
    },
  );
}
