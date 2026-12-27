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

  /// Reject `run rerun` ONLY for the ambient token (no "jobtoken" in
  /// GH_TOKEN) — the RELEASE_PAT-without-Actions:write shape of thread
  /// PRRT_kwDOTXdlLc7JRctF: the job token is accepted, the PAT is not.
  void rejectAmbientRerun() =>
      File('$stubDir/rerun-reject-ambient').writeAsStringSync('1');

  /// `gh run view` fails (probe failure inside the bounded watch).
  void failRerunView() => File('$stubDir/view-fail').writeAsStringSync('1');

  /// Make the n-th queued `run list` answer for [branch] emit one stderr
  /// line before its JSON (a gh exit-0 warning — the corruption vector of
  /// thread PRRT_kwDOTXdlLc7JRcuL).
  void warnRunList(String branch, int n, String warning) =>
      File('$stubDir/list/$branch-$n.warn').writeAsStringSync('$warning\n');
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
      [ -f "$GH_STUB_DIR/list/${branch:-default}-$next.warn" ] && cat "$GH_STUB_DIR/list/${branch:-default}-$next.warn" >&2
      jq -r "${jq_expr:-.}" < "$f" 2>/dev/null
    else
      echo '[]'
    fi
    exit 0 ;;
  "run rerun"*)
    printf 'rerun-token:%s\n' "${GH_TOKEN:-}" >> "$GH_STUB_DIR/gh.log"
    if [ -f "$GH_STUB_DIR/rerun-reject" ]; then
      echo "gh: rerun rejected (fixture)" >&2
      exit 1
    fi
    if [ -f "$GH_STUB_DIR/rerun-reject-ambient" ] && ! printf '%s' "${GH_TOKEN:-}" | grep -q jobtoken; then
      echo "gh: rerun rejected for the ambient token (fixture)" >&2
      exit 1
    fi
    exit 0 ;;
  "run view"*)
    if [ -f "$GH_STUB_DIR/view-fail" ]; then
      echo "gh: view probe failed (fixture)" >&2
      exit 1
    fi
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

MintFixture _runMint(MintFixture f, {Map<String, String> extraEnv = const {}}) {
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
      ...extraEnv,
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

  // Thread PRRT_kwDOTXdlLc7JRctF — the rerun credential. The mint call
  // sites set GH_TOKEN=RELEASE_PAT, documented for Actions:READ only
  // (docs/ci.md); a rerun needs Actions:WRITE. The mint steps DO carry
  // GITHUB_TOKEN (actions:write, build-mobile.yml:63) — a rejected ambient
  // rerun must fall back to it (an API rerun is not a push, so the
  // gh-1172 suppression does not apply), and a rejection with NO fallback
  // must name the missing grant so the next incident is a one-look
  // diagnosis.
  test(
    'gh-2842 rerun credential: the ambient token is rejected ⇒ the retry rides GITHUB_TOKEN (actions:write) and the mint proceeds',
    () {
      final f = _fixture('rerun-token-fallback');
      f.queueRunLists('v1.0.908', [
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
        '[{"status":"completed","conclusion":"success","event":"push","databaseId":424242}]',
      ]);
      f.setRerunView('completed', 'success');
      f.rejectAmbientRerun();
      f.queueRunLists('v1.0.909', [
        '[{"status":"completed","conclusion":"success","event":"push","databaseId":500}]',
      ]);
      _runMint(f, extraEnv: {'GITHUB_TOKEN': 'stub-jobtoken'});
      expect(
        f.exitCode,
        '0',
        reason:
            'the job-token fallback armed the recovery — mint proceeds: ${f.output}',
      );
      final rerunTokens = f.ghLog
          .where((l) => l.startsWith('rerun-token:'))
          .toList();
      expect(rerunTokens, contains('rerun-token:stub-token'));
      expect(rerunTokens, contains('rerun-token:stub-jobtoken'));
      expect(f.output, contains('gh-2842'));
      expect(f.tagExists('v1.0.909'), isTrue);
    },
  );

  test(
    'gh-2842 rerun credential: rejected with NO fallback token ⇒ the refusal names the missing Actions:write grant',
    () {
      final f = _fixture('rerun-rejected-no-fallback');
      f.queueRunLists('v1.0.908', [
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
      ]);
      f.rejectRerun();
      _runMint(f); // no GITHUB_TOKEN in the environment
      expect(f.exitCode, isNot('0'), reason: f.output);
      expect(f.output, contains('refusing to mint'));
      expect(
        f.output,
        contains('Actions:write'),
        reason:
            'the rejection must name the grant gap — not a shrug (the #1472 class)',
      );
      expect(
        f.ghLog.where((l) => l.startsWith('rerun-token:')).length,
        1,
        reason: 'no pointless second attempt without a fallback token',
      );
      expect(f.tagExists('v1.0.909'), isFalse);
      expect(f.pushes, isEmpty);
    },
  );

  // Thread PRRT_kwDOTXdlLc7JRcuL — a gh exit-0 stderr warning must not
  // corrupt the guard counts. With the stderr merged into the captured
  // JSON, both jq recomputes fail into the `|| echo 0` fallbacks and the
  // mint passes on a possibly still-red or in-flight train — silently
  // re-opening the duplicate-train class (AC4/E5).
  test(
    'gh-2842 probe hygiene: a gh exit-0 stderr warning on the FIRST probe ⇒ the RED refusal still fires',
    () {
      final f = _fixture('warn-first-probe');
      f.queueRunLists('v1.0.908', [
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
      ]);
      f.warnRunList('v1.0.908', 1, 'warning: gh upgrade 2.63.0 is available');
      _runMint(f);
      expect(f.exitCode, isNot('0'), reason: f.output);
      expect(f.output, contains('refusing to mint'));
      expect(f.output, contains('gh-2830'));
      expect(f.tagExists('v1.0.909'), isFalse);
      expect(f.pushes, isEmpty);
    },
  );

  test(
    'gh-2842 probe hygiene: a gh exit-0 stderr warning on the RE-PROBE ⇒ the guard verdict still fires (no silent fail-open)',
    () {
      final f = _fixture('warn-reprobe');
      f.queueRunLists('v1.0.908', [
        // First probe: clean RED.
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
        // Re-probe after a green-concluded rerun: the train re-armed and
        // is IN FLIGHT — but the answer carries a gh stderr warning.
        '[{"status":"in_progress","conclusion":null,"event":"push","databaseId":424242}]',
      ]);
      f.setRerunView('completed', 'success');
      f.warnRunList(
        'v1.0.908',
        2,
        'warning: gh config check failed, using defaults',
      );
      _runMint(f);
      expect(f.exitCode, isNot('0'), reason: f.output);
      expect(f.output, contains('IN FLIGHT'));
      expect(f.output, contains('rerun concluded success'));
      expect(f.tagExists('v1.0.909'), isFalse);
      expect(f.pushes, isEmpty);
    },
  );

  // Thread PRRT_kwDOTXdlLc7JRcvA — the watch-expiry branch is the path a
  // REAL train hits most (reruns routinely outlive the bounded watch):
  // armed → inconclusive → re-probe shows in_progress → the IN FLIGHT
  // refusal naming the outcome → the next tick mints. Coverage-only (it
  // passed on arrival — it pins the state machine).
  test(
    'gh-2842 watch expiry: an inconclusive rerun + a re-armed train ⇒ the IN FLIGHT refusal names the outcome',
    () {
      final f = _fixture('watch-expires-inflight');
      f.queueRunLists('v1.0.908', [
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
        '[{"status":"in_progress","conclusion":null,"event":"push","databaseId":424242}]',
      ]);
      f.setRerunView('in_progress', '');
      _runMint(
        f,
        extraEnv: {
          'RELEASE_TRAIN_RECOVERY_TRIES': '2',
          'RELEASE_TRAIN_RECOVERY_SLEEP': '0.05',
        },
      );
      expect(f.exitCode, isNot('0'), reason: f.output);
      expect(f.output, contains('IN FLIGHT'));
      expect(f.output, contains('still inconclusive'));
      expect(f.output, contains('The next tick re-arms'));
      expect(f.tagExists('v1.0.909'), isFalse);
      expect(f.pushes, isEmpty);
    },
  );

  // The `gh run view` probe-failure break (same thread): the watch must
  // record WHY it gave up, not burn the budget silently (digest item).
  test(
    'gh-2842 watch probe failure: a failing run view names the probe in the recovery outcome',
    () {
      final f = _fixture('watch-view-fails');
      f.queueRunLists('v1.0.908', [
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
        '[{"status":"completed","conclusion":"failure","event":"push","databaseId":424242}]',
      ]);
      f.failRerunView();
      _runMint(f);
      expect(f.exitCode, isNot('0'), reason: f.output);
      expect(f.output, contains('refusing to mint'));
      expect(f.output, contains('rerun watch probe failed'));
      expect(f.tagExists('v1.0.909'), isFalse);
      expect(f.pushes, isEmpty);
    },
  );
}
