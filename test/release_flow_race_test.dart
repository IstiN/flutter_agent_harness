// gh-1192 — release-flow race hardening (2026-10-03 incident, issue #1189),
// reworked gh-1522: the git TAG is the single source of truth for versions
// (the committed pubspec carries the 0.0.0-dev placeholder) and the
// release-bot file-bump flow is retired — auto_release.sh cuts the tag
// directly off main. Defect B's tag_release.sh race sandbox is gone with
// the retired flow.
//
// Defect A — daily-publish's pub.dev verify had no «release in flight»
//   class: between `git push <tag>` and the tag's ci.yml run becoming
//   visible/completing, the check read «no run» and false-errored —
//   auto-filing #1189 one minute before the healthy tag run completed.
//   The classification now lives in scripts/verify_pubdev_release.sh,
//   which derives the version under test from the LATEST REMOTE TAG.
//
// Behavioral coverage follows the release_hygiene_test.dart style: fixture
// git repos (bare origin + clones) and stubbed `gh`/`curl` on PATH. Git
// resolves to the real binary — the session PATH may carry shims
// (git-push-guard) that must never decide fixture behavior.
import 'dart:io';

import 'package:test/test.dart';

String read(String path) => File(path).readAsStringSync();

final _fixtureRoot = Directory.systemTemp.createTempSync('release-race-');

/// The real git binary for sandbox shims AND fixture helpers: the session
/// PATH may carry git-push-guard.sh shims — skip any copy of those plus
/// [skipDir] (the sandbox's own shim dir) so every git call resolves to a
/// real binary (same defense as release_hygiene_test.dart).
String _resolveRealGit([String? skipDir]) {
  for (final dir in (Platform.environment['PATH'] ?? '').split(':')) {
    if (dir.isEmpty || dir == skipDir) continue;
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
    _resolveRealGit(),
    args,
    workingDirectory: cwd,
    environment: env,
  );
  if (r.exitCode != 0) fail('fixture git $args failed: ${r.stderr}');
}

String _gitOut(List<String> args, {String? cwd}) {
  final r = Process.runSync(_resolveRealGit(), args, workingDirectory: cwd);
  if (r.exitCode != 0) fail('fixture git $args failed: ${r.stderr}');
  return r.stdout.toString().trim();
}

int _epoch(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;

/// Stub `bin/` dir: pass-through `git` (the resolved real binary), canned
/// `curl` (serves the pub.dev package API from GH_STUB_DIR), and a `gh`
/// stub answering `run list`/`run view` from canned JSON while logging
/// every invocation.
class StubEnv {
  StubEnv(this.bin, this.realGit);
  final String bin; // prepend to PATH
  final String realGit; // exported as FA_REAL_GIT for the git shim
}

StubEnv _installStubs(String dir) {
  final bin = Directory('$dir/bin')..createSync(recursive: true);
  final realGit = _resolveRealGit(bin.path);

  File('${bin.path}/git').writeAsStringSync(r'''
#!/usr/bin/env bash
# Fixture seam: a planted lsremote-fail-first marker makes the FIRST
# `git ls-remote` fail (a transient remote-visibility failure) while later
# calls pass through to the real binary.
if [ "$1" = "ls-remote" ] && [ -n "$GH_STUB_DIR" ] \
    && [ -f "$GH_STUB_DIR/lsremote-fail-first" ]; then
  c="$GH_STUB_DIR/lsremote-count"
  n=$(cat "$c" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$c"
  [ "$n" -eq 1 ] && exit 1
fi
exec "$FA_REAL_GIT" "$@"
''');

  // pub.dev package API: before the tag-run rerun lands, pub.dev serves the
  // OLD version; once $GH_STUB_DIR/rerun-done exists (planted by the gh
  // stub's `run rerun`), it serves the new one. A $GH_STUB_DIR/curl-fail
  // marker simulates an API outage; every invocation is logged to curl.log
  // so tests can assert the read happened (or never did).
  File('${bin.path}/curl').writeAsStringSync('''
#!/usr/bin/env bash
echo "\$*" >> "\$GH_STUB_DIR/curl.log"
if [ -f "\$GH_STUB_DIR/curl-fail" ]; then
  echo "curl: simulated pub.dev API failure" >&2
  exit 1
fi
# gh-1561 rework seam (review thread 8): fail every read AFTER N total
# reads — the shape of the pub.dev API going down MID-LEG (the top-of-leg
# reads serve the stale replica fine, a later re-read hits the outage).
# (2026-10-16 operator note: comment-only re-trigger — resets the
# validation_failed park (#633) for a fresh SM dispatch; no behavior
# change, the head was locally green: 92/92 in this suite.)
if [ -f "\$GH_STUB_DIR/curl-fail-after" ]; then
  c="\$GH_STUB_DIR/curl-fail-count"; n=\$(cat "\$c" 2>/dev/null || echo 0); n=\$((n+1)); echo "\$n" > "\$c"
  if [ "\$n" -gt "\$(cat "\$GH_STUB_DIR/curl-fail-after")" ]; then
    echo "curl: simulated pub.dev API failure" >&2
    exit 1
  fi
fi
# gh-1561 seam: flip to the NEW version after N total reads — the shape of
# a push run completing DURING the leg (the start-of-leg reads serve the
# stale replica; the post-run re-read catches up). Absent = legacy behavior.
if [ -f "\$GH_STUB_DIR/pubdev-switch-after" ]; then
  c="\$GH_STUB_DIR/curl-count"; n=\$(cat "\$c" 2>/dev/null || echo 0); n=\$((n+1)); echo "\$n" > "\$c"
  if [ "\$n" -gt "\$(cat "\$GH_STUB_DIR/pubdev-switch-after")" ]; then
    cat "\$GH_STUB_DIR/pubdev-new.json"
    exit 0
  fi
fi
# gh-2675 seam: serve the NEW version only after the NTH rerun — the shape
# of a `--failed` rerun concluding GREEN without publishing (the publish
# job was SKIPPED, never revived by --failed) and the FULL rerun actually
# publishing. When the seam is present it GOVERNS (the legacy
# rerun-done flip below is bypassed); absent = legacy behavior.
if [ -f "\$GH_STUB_DIR/pubdev-new-after-rerun" ]; then
  n="\$(cat "\$GH_STUB_DIR/rerun-count" 2>/dev/null || echo 0)"
  want="\$(cat "\$GH_STUB_DIR/pubdev-new-after-rerun")"
  if [ "\$n" -ge "\$want" ]; then
    cat "\$GH_STUB_DIR/pubdev-new.json"
    exit 0
  fi
else
  if [ -f "\$GH_STUB_DIR/rerun-done" ] && [ -f "\$GH_STUB_DIR/pubdev-new.json" ]; then
    cat "\$GH_STUB_DIR/pubdev-new.json"
    exit 0
  fi
fi
cat "\$GH_STUB_DIR/pubdev.json"
''');

  File('${bin.path}/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG_FILE"
cmd="$1"; shift || true
case "$cmd" in
  run)
    sub="$1"; shift || true
    case "$sub" in
      list)
        branch=""; jqf="."
        while [ $# -gt 0 ]; do
          case "$1" in
            --branch) branch="$2"; shift 2 ;;
            --jq) jqf="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        # Nth read of the same branch: runs-<branch>.N.json overrides the
        # base fixture when present — the past-grace re-read test (review
        # thread 2) plants a run on the SECOND read.
        cf="$GH_STUB_DIR/list-count-$branch"
        n=$(cat "$cf" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$cf"
        # gh-1561 rework seam (review thread 9): a transient gh failure on
        # the Nth read of a branch — exit 1 with empty stdout. The
        # registration wait must read it as «still pending» (#1370
        # doctrine), never die under set -e.
        if [ -f "$GH_STUB_DIR/gh-list-fail-on" ] \
            && [ "$n" -eq "$(cat "$GH_STUB_DIR/gh-list-fail-on")" ]; then
          echo "gh: simulated transient run-list failure" >&2
          exit 1
        fi
        f="$GH_STUB_DIR/runs-$branch.$n.json"
        [ -f "$f" ] || f="$GH_STUB_DIR/runs-$branch.json"
        [ -f "$f" ] || f="$GH_STUB_DIR/runs.json"
        [ -f "$f" ] || { echo "stub: no fixture for branch '$branch'" >&2; exit 1; }
        jq -r "$jqf" "$f"
        ;;
      view)
        id="$1"; shift || true
        raw_view_args="$*"
        jqf="."
        while [ $# -gt 0 ]; do
          case "$1" in --jq) jqf="$2"; shift 2 ;; *) shift ;; esac
        done
        # Nth read of the same run: run-<id>.N.json overrides the base
        # fixture when present — the terminal-wait tests plant a queued
        # first read and a completed later one (#1368).
        cf="$GH_STUB_DIR/view-count-$id"
        n=$(cat "$cf" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$cf"
        f="$GH_STUB_DIR/run-$id.$n.json"
        [ -f "$f" ] || f="$GH_STUB_DIR/run-$id.json"
        # gh-2675 seam: the SECOND rerun's view — when a fixture plants
        # run-<id>-post2.json it governs from the second rerun onward, so a
        # test can make recovery rung 1 green and rung 2 red (or vice versa).
        if [ -f "$GH_STUB_DIR/rerun-count" ] && [ "$(cat "$GH_STUB_DIR/rerun-count")" -ge 2 ] && [ -f "$GH_STUB_DIR/run-$id-post2.json" ]; then
          f="$GH_STUB_DIR/run-$id-post2.json"
        elif [ -f "$GH_STUB_DIR/rerun-done" ] && [ -f "$GH_STUB_DIR/run-$id-post.json" ]; then
          f="$GH_STUB_DIR/run-$id-post.json"
        fi
        # gh-3195 seam: a JOBS read (`--json jobs`) serves the
        # run-<id>-jobs.json fixture when planted — the publish job's own
        # conclusion INSIDE the run (a green run can carry a skipped
        # publish job). Absent = the base run fixture (no .jobs key → the
        # script's jq filter errors → an unreadable conclusion).
        case "$raw_view_args" in
          *"--json jobs"*)
            jf="$GH_STUB_DIR/run-$id-jobs.json"
            [ -f "$jf" ] && f="$jf" ;;
        esac
        [ -f "$f" ] || { echo "stub: no fixture for run '$id'" >&2; exit 1; }
        jq -r "$jqf" "$f"
        ;;
      watch) exit 0 ;;
      rerun)
        c="$GH_STUB_DIR/rerun-count"; n=$(cat "$c" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$c"
        touch "$GH_STUB_DIR/rerun-done"; exit 0 ;;
      *) exit 0 ;;
    esac
    ;;
  label) exit 0 ;;
  issue)
    case "$1" in
      list)
        # gh-3195 seam: the ci-red gate reader's issue listing — the
        # planted JSON array (open ci-red issues with their scope markers)
        # governs when present; the report flow's issues.tsv stays the
        # default. Neither planted → empty output (the gate fail-opens).
        if [ -f "$GH_STUB_DIR/ci-red-issues.json" ]; then
          cat "$GH_STUB_DIR/ci-red-issues.json"
        else
          cat "$GH_STUB_DIR/issues.tsv" 2>/dev/null
        fi
        exit 0 ;;
      close|comment|create) echo "https://github.com/OWNER/REPO/issues/99" ;;
      *) exit 0 ;;
    esac
    ;;
  api)
    # gh-3195 seam: the ci-red gate reader fetches per-issue comment
    # markers and the issue's author association. Serve canned fixtures
    # (default: no comment markers, NONE association) so the reader gets a
    # real verdict in the sandbox instead of failing open.
    case "$*" in
      *issues/*comments*)
        f="$GH_STUB_DIR/issue-comments.json"
        [ -f "$f" ] || printf '[]\n' > "$f"
        cat "$f"; exit 0 ;;
      *issues/*)
        f="$GH_STUB_DIR/issue-meta.json"
        [ -f "$f" ] || printf '{"author_association":"NONE"}\n' > "$f"
        cat "$f"; exit 0 ;;
    esac
    # gh-2830: daily_plan's verdict gate reads commits/<sha>/check-runs.
    # Default = the GREEN-head shape every plan fixture was written
    # against (Quality gate success; the path-filtered JS-engine and
    # binaries contexts satisfied by skip — GitHub required-check
    # parity). A fixture may override via check-runs.json.
    f="$GH_STUB_DIR/check-runs.json"
    [ -f "$f" ] || cat > "$f" <<'EOF2'
{"total_count": 3, "check_runs": [{"id": 1, "name": "Quality gate", "status": "completed", "conclusion": "success"}, {"id": 2, "name": "JS engine integration (quickjs-ng)", "status": "completed", "conclusion": "skipped"}, {"id": 3, "name": "Binaries smoke gate", "status": "completed", "conclusion": "skipped"}]}
EOF2
    jqf="."
    while [ $# -gt 0 ]; do
      case "$1" in --jq) jqf="$2"; shift 2 ;; *) shift ;; esac
    done
    jq -r "$jqf" "$f"
    ;;
  release)
    # auto_release.sh's GitHub Release creation — expected, quiet success.
    exit 0 ;;
  *)
    # gh-1192 review thread 3: a silently-swallowed unknown subcommand lets
    # script drift read green (a grown `gh api` call would no-op and every
    # fixture stays vacuous). Fail loudly so drift turns into a red test.
    echo "stub: unexpected gh invocation: $*" >&2
    exit 1 ;;
esac
''');

  for (final f in ['git', 'curl', 'gh']) {
    Process.runSync('chmod', ['+x', '${bin.path}/$f']);
  }
  return StubEnv(bin.path, realGit);
}

Map<String, String> _parseOutputs(String path) {
  final out = <String, String>{};
  for (final line in File(path).readAsLinesSync()) {
    final i = line.indexOf('=');
    if (i > 0) out[line.substring(0, i)] = line.substring(i + 1);
  }
  return out;
}

class VerifyRun {
  VerifyRun(this.exitCode, this.output, this.outputs, this.ghLog, this.origin);

  final int exitCode;
  final String output; // stdout+stderr
  final Map<String, String> outputs; // GITHUB_OUTPUT key=values
  final List<String> ghLog; // stubbed gh invocations
  final String origin; // the bare origin repo (re-arm assertions read it)

  String get status => outputs['status'] ?? '';
  bool get errored => output.contains('::error::');
  bool get inFlight => status == 'release-in-flight' && exitCode == 0;
}

/// Full sandbox for scripts/verify_pubdev_release.sh (the daily-publish
/// pubdev leg's check): a bare origin whose main carries the 0.0.0-dev
/// placeholder pubspec (seeded ONLY for the publish_to: none check —
/// gh-1522: the committed pubspec never carries the version) plus an
/// optional annotated tag `v[version]` backdated [tagAge] — the tag
/// DEFINES the version under test, which the script derives from
/// `git ls-remote --tags origin 'refs/tags/v*'` (a real git call against
/// this real origin, so no shim is needed for it). The annotated tagger
/// date is what %(creatordate:unix) reads back. A SHALLOW job clone the
/// script runs in, and stub gh/curl fixtures. [tagPresent]: false = no v*
/// tag on the remote at all → nothing has ever been released → the script
/// no-ops up-to-date. [staleTags] seeds older lightweight tags (E2: only
/// the LATEST tag is evaluated). [runsJson] is what
/// `gh run list --branch v<version>` serves ('[]' = the run is not visible
/// yet); [secondReadJson] overrides the SECOND read of that branch (the
/// past-grace re-read, review thread 2); [conclusion] is the completed
/// run's conclusion (served once the stub sees the run id);
/// [rerunToSuccess] makes the post-rerun view green;
/// [lsremoteFailFirst] makes the FIRST `git ls-remote` (the version
/// derivation) fail transiently — the script must fail OPEN (no tag read →
/// up-to-date), never alarm.
VerifyRun runVerify(
  String name, {
  String version = '0.1.497',
  String publishedVersion = '0.1.496',
  bool tagPresent = true,
  Duration tagAge = const Duration(seconds: 60),
  List<String> staleTags = const [],
  bool publishToNone = false,
  String? runsJson = '[]',
  String? secondReadJson,
  String? thirdReadJson,
  // gh-1561: flip the curl fixture to the NEW version after N total reads —
  // the shape of a push run completing during the leg (the top-of-leg reads
  // serve the stale replica, the post-success re-read catches up).
  int? pubdevSwitchAfterReads,
  // gh-1561: the re-arm's push destination override — 'origin' pushes to
  // this sandbox's bare remote (production derives the App-token URL).
  String? rearmPushTo,
  // gh-1561 rework seams (review threads 8/9): [pubdevApiDown] makes EVERY
  // pub.dev read fail (a full API outage at the top of the leg);
  // [curlFailAfterReads] fails every read AFTER N total reads (an outage
  // that starts MID-LEG, at the success-branch re-read); [ghListFailOnRead]
  // makes the Nth `gh run list` read of the tag branch fail transiently
  // (the registration wait must survive it).
  bool pubdevApiDown = false,
  int? curlFailAfterReads,
  int? ghListFailOnRead,
  String conclusion = 'success',
  bool rerunToSuccess = false,
  // gh-2675 fixture seam: pub.dev flips to the tag version only after the
  // NTH `gh run rerun` — models a `--failed` rerun that goes green WITHOUT
  // publishing (the publish job was skipped) and a FULL rerun that does.
  int? pubdevNewAfterRerun,
  // gh-2675 fixture seam: the SECOND recovery rung's conclusion — makes
  // rung 2 conclude differently from rung 1 (e.g. green rung 1, red rung 2
  // with publish still uploaded).
  String? secondConclusion,
  // #1368 fixture seams: the run-view Nth-read override (run-<id>.1.json)
  // serves a queued status before the base completed one — the
  // terminal-wait flip.
  bool lsremoteFailFirst = false,
  String? firstViewJson,
  Map<String, String> extraEnv = const {},
  // gh-3195 seams: [publishJobConclusion] plants the run-<id>-jobs.json
  // fixture (what `gh run view --json jobs` answers — the publish job's
  // own conclusion inside a green run); null = no jobs fixture (the jq
  // filter errors → an unreadable conclusion). [ciRedIssuesJson] plants
  // the open ci-red issue list the gate reader serves; null = nothing
  // planted → `gh issue list` answers empty → the reader fail-opens.
  String? publishJobConclusion,
  String? ciRedIssuesJson,
}) {
  final dir = Directory(
    '${_fixtureRoot.path}/verify-$name-${DateTime.now().microsecondsSinceEpoch}',
  )..createSync(recursive: true);
  final origin = '${dir.path}/origin.git';
  final seed = '${dir.path}/seed';
  final job = '${dir.path}/job';
  final stub = _installStubs(dir.path);
  final now = DateTime.now().toUtc();

  Directory(origin).createSync();
  _git(['init', '-q', '--bare', '-b', 'main', origin], cwd: dir.path);
  _git(['clone', '-q', origin, seed], cwd: dir.path);
  _git(['config', 'user.email', 't@t'], cwd: seed);
  _git(['config', 'user.name', 't'], cwd: seed);
  // gh-1522: the committed pubspec is the 0.0.0-dev placeholder — seeded
  // ONLY for the publish_to: none check; the version under test comes from
  // the remote tag below, never from this file.
  File('$seed/pubspec.yaml').writeAsStringSync(
    'name: demo\n'
    'version: 0.0.0-dev\n'
    '${publishToNone ? 'publish_to: none\n' : ''}',
  );
  _git(['add', '-A'], cwd: seed);
  _git(['commit', '-q', '-m', 'seed'], cwd: seed);
  // Stale older tags (E2 out-of-scope shape) — lightweight is fine, only
  // the annotated latest tag's tagger date is read back.
  for (final stale in staleTags) {
    _git(['tag', 'v$stale'], cwd: seed);
    _git(['push', '-q', 'origin', 'refs/tags/v$stale'], cwd: seed);
  }
  if (tagPresent) {
    // The annotated tag DEFINES the version under test; its tagger date is
    // backdated [tagAge].
    _git(
      ['tag', '-a', 'v$version', '-m', 'Release v$version'],
      cwd: seed,
      env: {'GIT_COMMITTER_DATE': '${_epoch(now.subtract(tagAge))}'},
    );
    _git(['push', '-q', 'origin', 'refs/tags/v$version'], cwd: seed);
  }
  _git(['push', '-q', 'origin', 'main'], cwd: seed);
  // The daily's checkout is SHALLOW (actions/checkout default fetch-depth
  // 1) — file:// so git honors --depth on the local transport.
  _git(['clone', '-q', '--depth', '1', 'file://$origin', job], cwd: dir.path);

  File(
    '${dir.path}/pubdev.json',
  ).writeAsStringSync('{"latest":{"version":"$publishedVersion"}}');
  File(
    '${dir.path}/pubdev-new.json',
  ).writeAsStringSync('{"latest":{"version":"$version"}}');
  File('${dir.path}/runs-v$version.json').writeAsStringSync(runsJson ?? '[]');
  if (secondReadJson != null) {
    File('${dir.path}/runs-v$version.2.json').writeAsStringSync(secondReadJson);
  }
  if (thirdReadJson != null) {
    File('${dir.path}/runs-v$version.3.json').writeAsStringSync(thirdReadJson);
  }
  if (pubdevSwitchAfterReads != null) {
    File(
      '${dir.path}/pubdev-switch-after',
    ).writeAsStringSync('$pubdevSwitchAfterReads');
  }
  if (lsremoteFailFirst) {
    File('${dir.path}/lsremote-fail-first').writeAsStringSync('');
  }
  if (pubdevApiDown) File('${dir.path}/curl-fail').writeAsStringSync('');
  if (curlFailAfterReads != null) {
    File(
      '${dir.path}/curl-fail-after',
    ).writeAsStringSync('$curlFailAfterReads');
  }
  if (ghListFailOnRead != null) {
    File('${dir.path}/gh-list-fail-on').writeAsStringSync('$ghListFailOnRead');
  }
  if (pubdevNewAfterRerun != null) {
    File(
      '${dir.path}/pubdev-new-after-rerun',
    ).writeAsStringSync('$pubdevNewAfterRerun');
  }
  if (secondConclusion != null) {
    File('${dir.path}/run-4242-post2.json').writeAsStringSync(
      '{"status":"completed","conclusion":"$secondConclusion"}',
    );
  }
  if (publishJobConclusion != null) {
    File('${dir.path}/run-4242-jobs.json').writeAsStringSync(
      '{"jobs":['
      '{"name":"Publish to pub.dev","status":"completed",'
      '"conclusion":"$publishJobConclusion"},'
      '{"name":"ci-red blocked-scope gate (gh-2872)","status":"completed",'
      '"conclusion":"success"}]}',
    );
  }
  if (ciRedIssuesJson != null) {
    File('${dir.path}/ci-red-issues.json').writeAsStringSync(ciRedIssuesJson);
  }

  // The run-view fixture mirrors EVERY listed run's status: a queued/
  // in_progress entry stays pending on `run view` (the terminal-wait polls
  // it); a completed one serves [conclusion]. With [firstViewJson] the FIRST
  // entry's first view serves that (still queued) and the base flips to
  // completed — the «reaches terminal within the wait» shape. Post-rerun,
  // the stub serves the -post.json success when [rerunToSuccess].
  void plantRun(String listJson) {
    if (listJson.isEmpty || listJson == '[]') return;
    final objs = RegExp(
      r'\{[^}]*\}',
    ).allMatches(listJson).map((m) => m.group(0)!).toList();
    var first = true;
    for (final obj in objs) {
      final id = RegExp(r'"databaseId":\s*(\d+)').firstMatch(obj)?.group(1);
      if (id == null) continue;
      final listed =
          RegExp(r'"status":\s*"([^"]+)"').firstMatch(obj)?.group(1) ??
          'completed';
      final base = (firstViewJson != null && first) || listed == 'completed'
          ? '{"status":"completed","conclusion":"$conclusion"}'
          : '{"status":"$listed","conclusion":null}';
      File('${dir.path}/run-$id.json').writeAsStringSync(base);
      if (rerunToSuccess) {
        File(
          '${dir.path}/run-$id-post.json',
        ).writeAsStringSync('{"status":"completed","conclusion":"success"}');
      }
      if (firstViewJson != null && first) {
        File('${dir.path}/run-$id.1.json').writeAsStringSync(firstViewJson);
      }
      first = false;
    }
  }

  if (runsJson != null) plantRun(runsJson);
  if (secondReadJson != null) plantRun(secondReadJson);
  if (thirdReadJson != null) plantRun(thirdReadJson);

  final outPath = '${dir.path}/github_output';
  final res = Process.runSync(
    'bash',
    [File('scripts/verify_pubdev_release.sh').absolute.path],
    workingDirectory: job,
    environment: {
      'PATH': '${stub.bin}:${Platform.environment['PATH']}',
      'FA_REAL_GIT': stub.realGit,
      'GITHUB_REPOSITORY': 'OWNER/REPO',
      'GH_TOKEN': 'stub',
      'GH_STUB_DIR': dir.path,
      'GH_LOG_FILE': '${dir.path}/gh.log',
      'GITHUB_OUTPUT': outPath,
      // Test seams — production defaults live in the script.
      'PUBDEV_READ_SLEEP_SECS': '0',
      'PUBDEV_POLL_SLEEP_SECS': '0',
      'RELEASE_APP_PUSH_URL': ?rearmPushTo,
      ...extraEnv,
    },
  );
  return VerifyRun(
    res.exitCode,
    '${res.stdout}${res.stderr}',
    File(outPath).existsSync() ? _parseOutputs(outPath) : {},
    File('${dir.path}/gh.log').existsSync()
        ? File('${dir.path}/gh.log').readAsLinesSync()
        : <String>[],
    origin,
  );
}

class ReportRun {
  ReportRun(this.exitCode, this.output, this.ghLog, this.summary);
  final int exitCode;
  final String output;
  final List<String> ghLog;
  final String summary;
}

/// Runs scripts/daily_publish_report.sh with the pubdev leg green and the
/// release-in-flight status override — the AC1 «no auto-filed issue» end of
/// the pipeline (issue filing lives in the report job, not the leg).
ReportRun runReport(String name, {String pubdevStatus = 'release-in-flight'}) {
  final dir = Directory(
    '${_fixtureRoot.path}/report-$name-${DateTime.now().microsecondsSinceEpoch}',
  )..createSync(recursive: true);
  final stub = _installStubs(dir.path);
  File('${dir.path}/issues.tsv').writeAsStringSync('');
  final summaryPath = '${dir.path}/summary.md';
  final res = Process.runSync(
    'bash',
    [File('scripts/daily_publish_report.sh').absolute.path],
    workingDirectory: dir.path,
    environment: {
      'PATH': '${stub.bin}:${Platform.environment['PATH']}',
      'FA_REAL_GIT': stub.realGit,
      'GITHUB_REPOSITORY': 'OWNER/REPO',
      'GITHUB_RUN_ID': '555',
      'GITHUB_SERVER_URL': 'https://github.com',
      'GH_TOKEN': 'stub',
      'GH_STUB_DIR': dir.path,
      'GH_LOG_FILE': '${dir.path}/gh.log',
      'GITHUB_STEP_SUMMARY': summaryPath,
      'NEXT_TAG': 'v0.1.498',
      'DAILY_PUBLISH_ASSIGNEE': 'ai-teammate',
      'LEG_TESTFLIGHT': 'skipped',
      'LEG_PLAY': 'skipped',
      'LEG_CLI': 'skipped',
      'LEG_WEBSITE': 'skipped',
      'LEG_ADDIN': 'skipped',
      'LEG_PUBDEV': 'success',
      'LEG_PUBDEV_STATUS': pubdevStatus,
      'LEG_PUBDEV_PUBSPEC': '0.1.497',
      'LEG_PUBDEV_PUBLISHED': '0.1.496',
    },
  );
  return ReportRun(
    res.exitCode,
    '${res.stdout}${res.stderr}',
    File('${dir.path}/gh.log').existsSync()
        ? File('${dir.path}/gh.log').readAsLinesSync()
        : <String>[],
    File(summaryPath).existsSync() ? File(summaryPath).readAsStringSync() : '',
  );
}

class PlanRun {
  PlanRun(this.exitCode, this.output, this.outputs, this.ghLog, this.curlLog);
  final int exitCode;
  final String output;
  final Map<String, String> outputs; // GITHUB_OUTPUT key=values
  final List<String> ghLog; // stubbed gh invocations
  final List<String> curlLog; // stubbed curl invocations

  bool get changed => outputs['changed'] == 'true';
}

/// Sandbox for scripts/daily_plan.sh (the daily-publish plan job's
/// «Detect main movement and derive versions» step): an origin whose main
/// carries the 0.0.0-dev placeholder pubspec plus an optional annotated
/// latest tag `v[latestTag]` (gh-1522: the tag is the single source of
/// truth — the script derives the re-arm comparison version and the
/// `pubspec_version` output from `git tag --sort=-v:refname` in the job
/// clone), a FULL job clone (the plan job checks out with fetch-depth: 0,
/// so `git rev-parse origin/main` and the tag sort must resolve), the
/// shared gh/curl stubs, and a `gh run list --branch main` fixture.
/// [tagPresent]: false = no v* tag at all → nothing has been released, so
/// the re-arm cannot fire and `pubspec_version` is empty.
/// [lastGreen]: 'head' — the newest successful scheduled daily ran at
/// main's current sha; 'older' — at an older sha (main moved); null — no
/// green all-legs daily recorded. [servedVersion] is what the pub.dev API
/// fixture serves (the re-arm compares it against `v[latestTag]`);
/// [pubdevApiDown] makes every curl fail (the re-arm must fail OPEN, never
/// block on an API outage).
PlanRun runPlan(
  String name, {
  String latestTag = '0.1.497',
  bool tagPresent = true,
  String? lastGreen,
  bool force = false,
  String? servedVersion,
  bool pubdevApiDown = false,
}) {
  final dir = Directory(
    '${_fixtureRoot.path}/plan-$name-${DateTime.now().microsecondsSinceEpoch}',
  )..createSync(recursive: true);
  final origin = '${dir.path}/origin.git';
  final seed = '${dir.path}/seed';
  final job = '${dir.path}/job';
  final stub = _installStubs(dir.path);

  Directory(origin).createSync();
  _git(['init', '-q', '--bare', '-b', 'main', origin], cwd: dir.path);
  _git(['clone', '-q', origin, seed], cwd: dir.path);
  _git(['config', 'user.email', 't@t'], cwd: seed);
  _git(['config', 'user.name', 't'], cwd: seed);
  // gh-1522: the committed pubspec is the 0.0.0-dev placeholder — the plan
  // gate reads only git tags and the pub.dev API.
  File(
    '$seed/pubspec.yaml',
  ).writeAsStringSync('name: demo\nversion: 0.0.0-dev\n');
  _git(['add', '-A'], cwd: seed);
  _git(['commit', '-q', '-m', 'seed'], cwd: seed);
  if (tagPresent) {
    _git(['tag', '-a', 'v$latestTag', '-m', 'Release v$latestTag'], cwd: seed);
    _git(['push', '-q', 'origin', 'main', 'refs/tags/v$latestTag'], cwd: seed);
  } else {
    _git(['push', '-q', 'origin', 'main'], cwd: seed);
  }
  final headSha = _gitOut(['rev-parse', 'HEAD'], cwd: seed);
  // The plan job's checkout is FULL (fetch-depth: 0) — origin/main and the
  // pushed tag must both resolve in the job clone.
  _git(['clone', '-q', origin, job], cwd: dir.path);

  File(
    '${dir.path}/pubdev.json',
  ).writeAsStringSync('{"latest":{"version":"${servedVersion ?? latestTag}"}}');
  final green = switch (lastGreen) {
    null => '[]',
    'head' =>
      '[{"headSha":"$headSha","event":"schedule","displayTitle":"Daily"}]',
    _ =>
      '[{"headSha":"0000000000000000000000000000000000000000","event":"schedule","displayTitle":"Daily"}]',
  };
  File('${dir.path}/runs-main.json').writeAsStringSync(green);
  if (pubdevApiDown) File('${dir.path}/curl-fail').writeAsStringSync('');

  final outPath = '${dir.path}/github_output';
  final res = Process.runSync(
    'bash',
    [File('scripts/daily_plan.sh').absolute.path],
    workingDirectory: job,
    environment: {
      'PATH': '${stub.bin}:${Platform.environment['PATH']}',
      'FA_REAL_GIT': stub.realGit,
      'GITHUB_REPOSITORY': 'OWNER/REPO',
      'GH_TOKEN': 'stub',
      'GH_STUB_DIR': dir.path,
      'GH_LOG_FILE': '${dir.path}/gh.log',
      'GITHUB_OUTPUT': outPath,
      if (force) 'FORCE': 'true',
    },
  );
  return PlanRun(
    res.exitCode,
    '${res.stdout}${res.stderr}',
    File(outPath).existsSync() ? _parseOutputs(outPath) : {},
    File('${dir.path}/gh.log').existsSync()
        ? File('${dir.path}/gh.log').readAsLinesSync()
        : <String>[],
    File('${dir.path}/curl.log').existsSync()
        ? File('${dir.path}/curl.log').readAsLinesSync()
        : <String>[],
  );
}

void main() {
  // ── AC1/AC4 — «release in flight» is neutral, never an alarm ────────────
  group('AC1/AC4 — verify classifies release-in-flight, no ::error::', () {
    test(
      '2026-10-03 timeline: tag 60s old, tag-run not visible yet -> neutral skip',
      () {
        final r = runVerify('incident-timeline');
        expect(r.exitCode, 0, reason: r.output);
        expect(r.inFlight, isTrue, reason: r.output);
        expect(r.errored, isFalse, reason: 'the #1189 false-alarm class');
        expect(
          r.outputs['run_url'] ?? '',
          isEmpty,
          reason: 'no run exists to link',
        );
        expect(r.output, contains('release in flight'));
        expect(
          r.ghLog.where((l) => l.contains('--branch v0.1.497')),
          hasLength(1),
          reason: 'the classification reads the tag-run list exactly once',
        );
      },
    );

    test('tag-run queued or in_progress -> skip, run linked', () {
      for (final status in ['queued', 'in_progress']) {
        final r = runVerify(
          'run-$status',
          runsJson:
              '[{"databaseId":4242,"status":"$status","conclusion":null,"event":"push"}]',
          extraEnv: const {'PUBDEV_MAX_POLLS': '2'},
        );
        expect(r.exitCode, 0, reason: r.output);
        expect(r.inFlight, isTrue, reason: r.output);
        expect(r.errored, isFalse, reason: r.output);
        expect(
          r.outputs['run_url'],
          'https://github.com/OWNER/REPO/actions/runs/4242',
        );
      }
    });

    test(
      'E1: run queued far past the grace window still skips, never alarms',
      () {
        final r = runVerify(
          'starved-run',
          tagAge: const Duration(hours: 3),
          runsJson:
              '[{"databaseId":4242,"status":"queued","conclusion":null,"event":"push"}]',
          extraEnv: const {'PUBDEV_MAX_POLLS': '2'},
        );
        expect(r.exitCode, 0, reason: r.output);
        expect(r.inFlight, isTrue, reason: r.output);
        expect(r.errored, isFalse, reason: r.output);
      },
    );

    test(
      'grace is tunable (RELEASE_FLIGHT_GRACE_SECS): 2h-old tag inside a 3h grace skips',
      () {
        final r = runVerify(
          'grace-knob',
          tagAge: const Duration(hours: 2),
          runsJson: '[]',
          extraEnv: {'RELEASE_FLIGHT_GRACE_SECS': '10800'},
        );
        expect(r.inFlight, isTrue, reason: r.output);
        expect(r.errored, isFalse, reason: r.output);
      },
    );
  });

  // ── AC2 — genuine trigger failure still alarms, unchanged text ──────────
  group('AC2 — genuine failures keep the existing alarm', () {
    const expectedError =
        'v0.1.497 has no ci.yml run — the tag-publish never '
        'triggered (no run registered past the 900s grace window). Manual '
        'fix: re-push the tag (git push origin v0.1.497 --force) or run '
        'ci.yml on the tag ref.';

    test('tag past grace with NO run -> the exact current error text', () {
      final r = runVerify(
        'expired-no-run',
        tagAge: const Duration(hours: 2),
        runsJson: '[]',
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(r.errored, isTrue);
      expect(r.output, contains(expectedError));
      expect(
        r.ghLog.where((l) => l.contains('--branch v0.1.497')),
        hasLength(2),
        reason:
            'the alarm fires only after one spaced re-read (review thread 2)',
      );
    });

    test('review thread 2 (E4 residual): run registers between the reads -> '
        'the past-grace re-read finds it and the leg skips, never alarms', () {
      // An operator re-pushed the stale tag while the daily was between its
      // `git ls-remote` and the `gh run list`: the first read saw nothing,
      // the tag is past the grace — the old code false-errored here. The
      // re-read must find the fresh (queued) run and classify in-flight.
      final r = runVerify(
        'repush-second-read',
        tagAge: const Duration(hours: 2),
        runsJson: '[]',
        secondReadJson:
            '[{"databaseId":4242,"status":"queued","conclusion":null,"event":"push"}]',
        extraEnv: const {'PUBDEV_MAX_POLLS': '2'},
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.inFlight, isTrue, reason: r.output);
      expect(r.errored, isFalse, reason: 'the #1189 false-alarm class');
      expect(
        r.outputs['run_url'],
        'https://github.com/OWNER/REPO/actions/runs/4242',
      );
      expect(
        r.ghLog.where((l) => l.contains('--branch v0.1.497')),
        hasLength(2),
        reason: 'exactly one spaced re-read, then the run governs (E1)',
      );
    });

    test('completed run succeeded (publish job RAN) but pub.dev behind -> '
        'publish-did-not-upload alarm', () {
      final r = runVerify(
        'success-but-behind',
        runsJson:
            '[{"databaseId":4242,"status":"completed","conclusion":"success","event":"push"}]',
        // gh-3195: the alarm keys on the publish job having RAN — a
        // green run whose publish job was skipped (gh-2872 gate, fa#456
        // transitive skip) is classified separately, never alarmed.
        publishJobConclusion: 'success',
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(r.errored, isTrue);
      expect(r.output, contains('publish did not upload'));
      expect(
        r.ghLog.where((l) => l.contains('run rerun')),
        isEmpty,
        reason: 'a green run must not be rerun',
      );
    });

    test('completed run failed -> the existing rerun recovery path fires', () {
      final r = runVerify(
        'rerun-recovers',
        runsJson:
            '[{"databaseId":4242,"status":"completed","conclusion":"failure","event":"push"}]',
        conclusion: 'failure',
        rerunToSuccess: true,
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.status, 'recovered');
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && l.contains('--failed'),
        ),
        hasLength(1),
      );
    });

    // gh-2675 — the 2026-12-07 v1.0.849 class: a gate leg died on a
    // degraded runner, the publish job never ran (SKIPPED by the needs-red
    // transitive skip, fa#456 — never FAILED), and `rerun --failed` cannot
    // revive a skipped job: that rerun concludes GREEN with publish still
    // skipped and pub.dev never catches up. The leg must escalate to ONE
    // full rerun (every job re-runs, including the skipped publish chain)
    // before reaching the manual alarm.
    test('gh-2675: green --failed rerun without publish (skipped publish) '
        'escalates to a FULL rerun and recovers', () {
      final r = runVerify(
        'skipped-publish-escalates',
        runsJson:
            '[{"databaseId":4242,"status":"completed","conclusion":"failure","event":"push"}]',
        conclusion: 'failure',
        rerunToSuccess: true,
        // pub.dev flips only after the SECOND rerun — the --failed rerun
        // goes green without publishing; the full rerun publishes.
        pubdevNewAfterRerun: 2,
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.status, 'recovered');
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && l.contains('--failed'),
        ),
        hasLength(1),
        reason: 'rung 1 is the targeted --failed rerun',
      );
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && !l.contains('--failed'),
        ),
        hasLength(1),
        reason: 'rung 2 is the FULL rerun (no --failed flag)',
      );
      expect(r.outputs['published'], '0.1.497');
    });

    test('gh-2675: a rerun that goes RED fails loud without escalating '
        '(a fresh allocation cannot fix a defect)', () {
      final r = runVerify(
        'rerun-red-no-escalation',
        runsJson:
            '[{"databaseId":4242,"status":"completed","conclusion":"failure","event":"push"}]',
        conclusion: 'failure',
        // rerunToSuccess stays false — the post-rerun view stays red.
        pubdevNewAfterRerun: 2,
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(r.errored, isTrue);
      expect(r.output, contains('failed again'));
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && !l.contains('--failed'),
        ),
        isEmpty,
        reason: 'a red rerun must not burn a full-rerun escalation',
      );
    });

    test('gh-2675: a rerun that goes RED while its publish job still uploaded '
        'recovers — pub.dev is the source of truth (gh-1522)', () {
      // The degraded-runner flake recurs on the rerun: an UNRELATED leg
      // goes red while the publish job succeeds. The old (pre-gh-2675)
      // flow recovered here; the first gh-2675 revision regressed it by
      // hard-exiting on the red conclusion before consulting pub.dev.
      final r = runVerify(
        'rerun-red-but-published',
        runsJson:
            '[{"databaseId":4242,"status":"completed","conclusion":"failure","event":"push"}]',
        conclusion: 'failure',
        rerunToSuccess: false, // the rerun stays red…
        pubdevNewAfterRerun: 1, // …but the publish job uploaded
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.status, 'recovered');
      expect(
        r.errored,
        isFalse,
        reason:
            'an ::error:: annotation would file the manual-publish issue '
            'while the store already serves the version',
      );
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && !l.contains('--failed'),
        ),
        isEmpty,
        reason: 'a red rung-1 rerun must not burn the full-rerun rung',
      );
    });

    test('gh-2675: a green rung-1 + red FULL rerun whose publish still uploaded '
        'recovers the same way (symmetric poll-before-alarm)', () {
      final r = runVerify(
        'full-rerun-red-but-published',
        runsJson:
            '[{"databaseId":4242,"status":"completed","conclusion":"failure","event":"push"}]',
        conclusion: 'failure',
        rerunToSuccess: true, // rung 1 green (publish still skipped)
        secondConclusion: 'failure', // rung 2 red (duplicate-upload or flake)
        pubdevNewAfterRerun: 2, // …but the publish job uploaded at rung 2
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.status, 'recovered');
      expect(r.errored, isFalse, reason: r.output);
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && !l.contains('--failed'),
        ),
        hasLength(1),
        reason: 'rung 2 is the FULL rerun (no --failed flag)',
      );
    });

    test('gh-2675: a green FULL rerun that still does not publish is the '
        'manual alarm — exactly one escalation, never a loop', () {
      final r = runVerify(
        'full-rerun-still-stuck',
        runsJson:
            '[{"databaseId":4242,"status":"completed","conclusion":"failure","event":"push"}]',
        conclusion: 'failure',
        rerunToSuccess: true,
        // 99 reruns: pub.dev NEVER serves the tag version — both reruns
        // go green, nothing uploads → the manual alarm, no loop.
        pubdevNewAfterRerun: 99,
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(r.errored, isTrue);
      expect(r.output, contains('publish did not upload'));
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && l.contains('--failed'),
        ),
        hasLength(1),
      );
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && !l.contains('--failed'),
        ),
        hasLength(1),
        reason: 'the escalation fires exactly once — no rerun loop',
      );
    });

    test(
      'E4: re-pushed OLD tag with a fresh run never reads «never triggered»',
      () {
        final r = runVerify(
          'repushed-old-tag',
          tagAge: const Duration(hours: 2),
          runsJson:
              '[{"databaseId":4242,"status":"queued","conclusion":null,"event":"push"}]',
          extraEnv: const {'PUBDEV_MAX_POLLS': '2'},
        );
        expect(r.exitCode, 0, reason: r.output);
        expect(r.errored, isFalse, reason: r.output);
        expect(
          r.output,
          isNot(contains('never triggered')),
          reason: 'the re-push manual fix path must keep working (E4)',
        );
      },
    );
  });

  // ── gh-3195 — a green run whose publish job was SKIPPED is not a
  // «publish did not upload» defect ────────────────────────────────────────
  // The gh-2872 ci-red fail-closed gate SKIPS the publish job (a skip
  // never reddens the run) while any ci-red issue is open: tag run
  // 5327985035 (v1.0.944) concluded success with "Publish to pub.dev"
  // SKIPPED and pub.dev stale since v1.0.937 — the old success branch read
  // that as a genuine publish defect and demanded a manual publish that
  // cannot work (pub.dev trusted publishing is OIDC-from-tag-push only).
  // The publish job's OWN conclusion governs the classification.
  group('gh-3195 — green run + skipped publish job classifies the skip', () {
    const greenPushRun =
        '[{"databaseId":4242,"status":"completed","conclusion":"success","event":"push"}]';
    test('ci-red gate holds publish -> neutral publish-gate-held naming the '
        'blocker, no alarm, no rerun', () {
      final r = runVerify(
        'gate-held-skip',
        runsJson: greenPushRun,
        conclusion: 'success',
        publishJobConclusion: 'skipped',
        ciRedIssuesJson:
            '[{"number":2910,"body":"**Failed/cancelled jobs:** Advance '
            'vpinned marker [failure] <!-- fa-ci-red-scopes {\\"scopes\\":'
            '[\\"macos\\",\\"provenance\\",\\"publish\\"]} -->","author":'
            '{"login":"github-actions[bot]"}}]',
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.errored, isFalse, reason: r.output);
      expect(r.status, 'publish-gate-held');
      expect(r.output, contains('2910'));
      expect(
        r.ghLog.where((l) => l.contains('run rerun')),
        isEmpty,
        reason: 'a gate-held skip is never recoverable by a rerun',
      );
    });

    test('gate clear NOW -> the gh-2675 FULL rerun revives the skipped '
        'publish chain (recovered)', () {
      final r = runVerify(
        'gate-clear-revive',
        runsJson: greenPushRun,
        conclusion: 'success',
        publishJobConclusion: 'skipped',
        ciRedIssuesJson: '[]',
        rerunToSuccess: true,
        pubdevNewAfterRerun: 1,
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.status, 'recovered', reason: r.output);
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && !l.contains('--failed'),
        ),
        hasLength(1),
        reason: 'exactly one FULL rerun revives the skipped publish chain',
      );
    });

    test('gate read fails (fail-open) -> neutral skip, cause unobserved, '
        'never the upload alarm, no rerun', () {
      final r = runVerify(
        'gate-read-failed',
        runsJson: greenPushRun,
        conclusion: 'success',
        publishJobConclusion: 'skipped',
        // no ciRedIssuesJson: the stub answers an EMPTY issue list → the
        // gate reader fail-opens with its «fail-open, every scope runs»
        // warning — the skip's cause is unobservable this run.
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.errored, isFalse, reason: r.output);
      expect(r.status, 'release-in-flight', reason: r.output);
      expect(
        r.ghLog.where((l) => l.contains('run rerun')),
        isEmpty,
        reason: 'an unobserved skip cause never triggers a recovery rerun',
      );
    });

    test('unreadable publish-job conclusion (no jobs fixture) -> neutral '
        'skip, never the upload alarm', () {
      final r = runVerify(
        'jobs-unreadable',
        runsJson: greenPushRun,
        conclusion: 'success',
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.errored, isFalse, reason: r.output);
      expect(r.status, 'release-in-flight', reason: r.output);
    });

    test('publish job RAN (conclusion success) and pub.dev stale -> the '
        'genuine-defect alarm stays', () {
      final r = runVerify(
        'publish-ran-stale',
        runsJson: greenPushRun,
        conclusion: 'success',
        publishJobConclusion: 'success',
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(r.errored, isTrue);
      expect(r.output, contains('publish did not upload'));
    });

    test('report renders publish-gate-held as a neutral skip (never ✅)', () {
      final report = read('scripts/daily_publish_report.sh');
      expect(report, contains('publish-gate-held'));
      expect(report, contains('skipped: publication held'));
    });
  });

  // ── gh-1561 — never-triggered self-heal: App-token tag re-arm ────────────
  // The 2026-10-12 v1.0.557 class: the tag landed (App-token push + GitHub
  // Release) but its PUSH twin never registered, and the daily's never-
  // triggered alarm is manual-only. The leg must first try to re-arm the
  // tag (same commit, fresh annotated tag object — a new tag-push event),
  // and only alarm when that cannot produce a run.
  group('gh-1561 — never-triggered arms re-arm the tag, then alarm', () {
    test(
      're-arm registers the fresh push run -> the leg continues with it (neutral skip)',
      () {
        final r = runVerify(
          'rearm-registers',
          tagAge: const Duration(hours: 2),
          runsJson: '[]',
          secondReadJson: '[]',
          thirdReadJson:
              '[{"databaseId":4242,"status":"queued","conclusion":null,"event":"push"}]',
          rearmPushTo: 'origin',
          extraEnv: const {
            'RELEASE_APP_TOKEN': 'stub-token',
            'PUBDEV_MAX_POLLS': '2',
          },
        );
        expect(r.exitCode, 0, reason: r.output);
        expect(r.inFlight, isTrue, reason: r.output);
        expect(r.errored, isFalse, reason: 'no alarm when the re-arm heals');
        expect(r.output, contains('re-armed'));
        expect(
          r.outputs['run_url'],
          'https://github.com/OWNER/REPO/actions/runs/4242',
        );
        // The re-arm must NEVER move the commit: only the tagger date moves.
        // Two directions pinned: the fresh object is cut ~now, and the
        // seeded 2h-backdated object is gone (a no-op same-oid push would
        // have left the backdate in place — not a re-arm).
        final taggerDate = int.parse(
          _gitOut([
            'for-each-ref',
            'refs/tags/v0.1.497',
            '--format=%(creatordate:unix)',
          ], cwd: r.origin),
        );
        final actual = DateTime.fromMillisecondsSinceEpoch(
          taggerDate * 1000,
          isUtc: true,
        );
        final now = DateTime.now().toUtc();
        expect(
          now.difference(actual).inMinutes.abs(),
          lessThan(10),
          reason: 'the re-arm re-cut the tag object (tagger date ~now)',
        );
        expect(
          actual.isBefore(now.subtract(const Duration(minutes: 90))),
          isFalse,
          reason: 'the seeded 2h-backdated tag object must have been replaced',
        );
      },
    );

    test(
      're-armed run completes during the leg and pub.dev caught up -> green',
      () {
        final r = runVerify(
          'rearm-completes-green',
          tagAge: const Duration(hours: 2),
          runsJson: '[]',
          secondReadJson: '[]',
          thirdReadJson:
              '[{"databaseId":4242,"status":"completed","conclusion":"success","event":"push"}]',
          pubdevSwitchAfterReads: 3,
          rearmPushTo: 'origin',
          extraEnv: const {'RELEASE_APP_TOKEN': 'stub-token'},
        );
        expect(r.exitCode, 0, reason: r.output);
        expect(r.errored, isFalse, reason: r.output);
        expect(r.status, 'up-to-date', reason: r.output);
        expect(r.outputs['published'], '0.1.497');
        expect(
          r.output,
          contains('pub.dev now serves 0.1.497'),
          reason: 'the fresh run green + caught-up pub.dev is NOT an alarm',
        );
      },
    );

    test('re-arm push fails -> the exact manual-fix alarm, unchanged', () {
      final r = runVerify(
        'rearm-push-fails',
        tagAge: const Duration(hours: 2),
        runsJson:
            '[{"databaseId":777,"status":"completed","conclusion":"success","event":"release"}]',
        extraEnv: const {
          'RELEASE_APP_TOKEN': 'stub-token',
          'RELEASE_APP_PUSH_URL': '/nonexistent-rearm-target',
        },
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(r.errored, isTrue);
      expect(
        r.output,
        contains(
          'only non-push run(s) exist — the publish job fires on push-event tag runs only',
        ),
      );
      expect(
        r.ghLog.where((l) => l.contains('--branch v0.1.497')),
        hasLength(2),
        reason: 'a failed re-arm must not read the run list again',
      );
    });

    test('re-arm pushed but the fresh run is not registered yet -> neutral '
        'skip (the next daily re-verifies)', () {
      final r = runVerify(
        'rearm-not-registered',
        tagAge: const Duration(hours: 2),
        runsJson: '[]',
        secondReadJson: '[]',
        rearmPushTo: 'origin',
        extraEnv: const {'RELEASE_APP_TOKEN': 'stub-token'},
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.inFlight, isTrue, reason: r.output);
      expect(
        r.errored,
        isFalse,
        reason: 'an unregistered fresh run is unobserved, never failed (#1370)',
      );
      expect(r.output, contains('was re-armed by this leg'));
      expect(
        r.outputs['run_url'] ?? '',
        isEmpty,
        reason: 'no run exists to link yet',
      );
      expect(
        r.ghLog.where((l) => l.contains('--branch v0.1.497')),
        hasLength(8),
        reason: 'initial + grace re-read + 6 registration reads (default)',
      );
    });
  });

  // ── gh-1561 rework — review threads 8/9/10 ─────────────────────────────
  // Thread 8: read_published_version() must PROPAGATE failure — a command-
  // substitution call site drops set -e (inherit_errexit is off), so an
  // API outage used to read as published="" and could drive classification
  // (worst case: the re-arm force-push) on NO data at all. Thread 9: the
  // registration wait's fetch_runs is guarded like the terminal-wait loop
  // (#1370 doctrine). Thread 10: the mint's least-privilege ceiling must
  // ride an input the pinned action actually honors.
  group('gh-1561 rework — pub.dev outage semantics + guarded registration wait', () {
    test('pub.dev API down at the top of the leg -> loud classify failure', () {
      // Pre-PR semantics restored (thread 8): the top-of-leg read ran in
      // the main shell under set -e and one failed read exited loudly. The
      // extracted helper must reproduce that — an outage must never read
      // as published="" and slip into the behind-classification.
      final r = runVerify('api-down-top', pubdevApiDown: true);
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(r.errored, isTrue, reason: r.output);
      expect(
        r.output,
        contains('::error::pub.dev API unreachable — cannot classify'),
      );
      expect(
        r.status,
        isNot('release-in-flight'),
        reason: 'no data must never masquerade as a neutral skip',
      );
      expect(
        r.ghLog,
        isEmpty,
        reason:
            'the leg dies at the top read — no classification or '
            'recovery reads on empty data',
      );
    });

    test('API outage must never fire the re-arm (no recovery on empty data)', () {
      // The headline consequence from review thread 8: with published=""
      // the old code classified «behind», reached the never-triggered arm
      // and FORCE-PUSHED the tag purely because the API was unreachable.
      final r = runVerify(
        'api-down-no-rearm',
        tagAge: const Duration(hours: 2),
        runsJson:
            '[{"databaseId":777,"status":"completed","conclusion":"success","event":"release"}]',
        rearmPushTo: 'origin',
        pubdevApiDown: true,
        extraEnv: const {'RELEASE_APP_TOKEN': 'stub-token'},
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(
        r.output,
        contains('::error::pub.dev API unreachable — cannot classify'),
      );
      expect(r.output, isNot(contains('re-armed')), reason: r.output);
      expect(
        r.ghLog.where((l) => l.contains('--branch v0.1.497')),
        isEmpty,
        reason: 'no run-list reads -> no re-arm decision, ever',
      );
      // The seeded 2h-backdated tag object is UNTOUCHED — the re-arm (a
      // state-changing force-push + full ci.yml cascade) never fired.
      final taggerDate = int.parse(
        _gitOut([
          'for-each-ref',
          'refs/tags/v0.1.497',
          '--format=%(creatordate:unix)',
        ], cwd: r.origin),
      );
      final actual = DateTime.fromMillisecondsSinceEpoch(
        taggerDate * 1000,
        isUtc: true,
      );
      expect(
        actual.isBefore(
          DateTime.now().toUtc().subtract(const Duration(minutes: 90)),
        ),
        isTrue,
        reason: 'the seeded backdate survives — the re-arm never fired',
      );
    });

    test('pub.dev goes down mid-leg at the success re-read -> neutral skip', () {
      // The second call site (thread 8): the top-of-leg reads serve the
      // stale replica, the push run is green, then the API drops before the
      // success-branch re-read — outcome UNOBSERVED, never a false
      // «publish did not upload» and never a false green.
      final r = runVerify(
        'api-down-success-reread',
        runsJson:
            '[{"databaseId":4242,"status":"completed","conclusion":"success","event":"push"}]',
        curlFailAfterReads: 3,
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.inFlight, isTrue, reason: r.output);
      expect(r.errored, isFalse, reason: r.output);
      expect(r.output, contains('outcome unobserved'));
      expect(r.output, isNot(contains('publish did not upload')));
    });

    test('transient gh failure inside the registration wait -> still-pending, '
        'never a dead leg (thread 9)', () {
      // The 4th branch-list read (the 2nd registration read) fails
      // transiently — under set -e the unguarded assignment used to kill
      // the leg exactly when the self-heal was mid-flight.
      final r = runVerify(
        'rearm-gh-blip',
        tagAge: const Duration(hours: 2),
        runsJson: '[]',
        secondReadJson: '[]',
        rearmPushTo: 'origin',
        ghListFailOnRead: 4,
        extraEnv: const {'RELEASE_APP_TOKEN': 'stub-token'},
      );
      expect(
        r.exitCode,
        0,
        reason: 'a gh blip must not kill the leg: ${r.output}',
      );
      expect(r.inFlight, isTrue, reason: r.output);
      expect(r.errored, isFalse, reason: r.output);
      expect(r.output, contains('was re-armed by this leg'));
      expect(
        r.output,
        contains('transient gh failure reading the run list (attempt 2/6)'),
        reason: r.output,
      );
      expect(
        r.ghLog.where((l) => l.contains('--branch v0.1.497')),
        hasLength(8),
        reason: 'the failed read still consumed its registration attempt',
      );
    });

    test('wiring: the pubdev mint ceiling rides the WORKING granular input '
        '(thread 10)', () {
      // Verified against the pinned action (v3.2.0, bcd2ba49): action.yml
      // defines NO composite `permissions` input (GitHub warns `Unexpected
      // input(s) 'permissions'` and the action never reads it — the
      // round-1 author reply was right), but it DOES define the generated
      // `permission-*` inputs, which the action turns into the mint
      // request's permissions map. The ceiling must ride the honored input.
      final daily = read('.github/workflows/daily-publish.yml');
      final mintAt = daily.indexOf('actions/create-github-app-token@');
      expect(
        mintAt,
        greaterThan(-1),
        reason: 'the pubdev leg mints the re-arm token',
      );
      final mintEnd = daily.indexOf('- name: Verify pub.dev', mintAt);
      expect(mintEnd, greaterThan(mintAt));
      final mintBlock = daily.substring(mintAt, mintEnd);
      expect(
        mintBlock,
        contains('permission-contents: write'),
        reason:
            'the least-privilege ceiling (contents:write — the tag '
            're-push) must come from the honored input',
      );
      expect(
        mintBlock,
        isNot(contains(RegExp(r'^\s*permissions:', multiLine: true))),
        reason:
            'the composite `permissions` key is dead at this pin — '
            'keeping it would overclaim a ceiling that does not exist',
      );
    });
  });

  // ── #1368 — twin-run selection, bounded waits, true-state errors ─────────
  group('#1368 — push-twin selection and the bounded waits', () {
    test(
      'release-event-only runs past grace -> «never triggered», the exit-65 arm named',
      () {
        // The old release arm: the release twin attempted the publish pub.dev
        // OIDC always rejects. Its failure must read as never-published, and
        // recovery must never rerun THAT twin. The tag is aged past the 900s
        // grace (20 min) — INSIDE the grace the selection correctly keeps the
        // leg in the neutral in-flight class (pinned by the young-tag
        // companion case below); the alarm branch is grace-expired only.
        final r = runVerify(
          'release-twin-only',
          tagAge: const Duration(minutes: 20),
          runsJson:
              '[{"databaseId":77,"status":"completed","conclusion":"failure","event":"release"}]',
        );
        expect(r.exitCode, isNot(0), reason: r.output);
        expect(r.errored, isTrue);
        expect(
          r.output,
          contains(
            'never triggered (only non-push run(s) exist — the publish job fires on push-event tag runs only)',
          ),
        );
        expect(
          r.ghLog.where((l) => l.contains('run rerun')),
          isEmpty,
          reason: 'rerunning the release twin can never publish',
        );
      },
    );

    test(
      'young tag with release-only runs visible -> grace skip, never alarms',
      () {
        // #1370 review: auto_release.sh creates the GitHub Release in the same
        // run that pushes the tag — a release-event twin can register while
        // the push twin has not. Within the grace window (60s-old tag <
        // 900s) this is release-in-flight, NOT «never triggered» (the #1189
        // false-alarm class). Companion to the grace-expired alarm case
        // above: both branches pinned.
        final r = runVerify(
          'young-release-twin',
          runsJson:
              '[{"databaseId":77,"status":"queued","conclusion":null,"event":"release"}]',
        );
        expect(r.exitCode, 0, reason: r.output);
        expect(r.inFlight, isTrue, reason: r.output);
        expect(r.errored, isFalse, reason: r.output);
        expect(r.output, isNot(contains('never triggered')));
      },
    );

    test(
      'release-only run registers on the spaced re-read -> still alarms (past grace)',
      () {
        final r = runVerify(
          'release-twin-second-read',
          tagAge: const Duration(hours: 2),
          runsJson: '[]',
          secondReadJson:
              '[{"databaseId":77,"status":"completed","conclusion":"failure","event":"release"}]',
        );
        expect(r.exitCode, isNot(0), reason: r.output);
        expect(r.errored, isTrue);
        expect(r.output, contains('only non-push run(s) exist'));
      },
    );

    test('twin runs: recovery targets the PUSH twin, never the release twin', () {
      final r = runVerify(
        'twin-runs',
        runsJson:
            '[{"databaseId":55,"status":"completed","conclusion":"failure","event":"release"},'
            '{"databaseId":4242,"status":"completed","conclusion":"failure","event":"push"}]',
        conclusion: 'failure',
        rerunToSuccess: true,
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.status, 'recovered');
      expect(
        r.outputs['run_url'],
        'https://github.com/OWNER/REPO/actions/runs/4242',
        reason: 'the push twin is the only OIDC-valid publisher',
      );
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && l.contains('--failed'),
        ),
        hasLength(1),
      );
      expect(r.ghLog.where((l) => l.contains('run rerun 55')), isEmpty);
    });

    test('pending push run reaches terminal within the wait -> classified', () {
      final r = runVerify(
        'terminal-flip',
        runsJson:
            '[{"databaseId":4242,"status":"queued","conclusion":null,"event":"push"}]',
        firstViewJson: '{"status":"queued","conclusion":null}',
        conclusion: 'failure',
        rerunToSuccess: true,
        extraEnv: const {'PUBDEV_MAX_POLLS': '4'},
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.status, 'recovered', reason: r.output);
      expect(
        r.ghLog.where(
          (l) => l.contains('run rerun 4242') && l.contains('--failed'),
        ),
        hasLength(1),
      );
    });

    test(
      'pending push run past the terminal-wait budget -> neutral skip, no error',
      () {
        // Acceptance 3: a simulated slow tag-ci (queued) must NOT fail the
        // verify with the «never triggered» message — the outcome is merely
        // unobserved.
        final r = runVerify(
          'terminal-budget-lapse',
          runsJson:
              '[{"databaseId":4242,"status":"queued","conclusion":null,"event":"push"}]',
          extraEnv: const {'PUBDEV_MAX_POLLS': '2'},
        );
        expect(r.exitCode, 0, reason: r.output);
        expect(r.inFlight, isTrue, reason: r.output);
        expect(r.errored, isFalse, reason: r.output);
        expect(r.output, contains('unobserved'));
        expect(r.output, isNot(contains('never triggered')));
      },
    );
  });

  // ── unchanged paths pinned ────────────────────────────────────────────────
  group('verify — unchanged paths', () {
    test('up-to-date: pub.dev serves the tag version -> green no-op', () {
      final r = runVerify('up-to-date', publishedVersion: '0.1.497');
      expect(r.exitCode, 0, reason: r.output);
      expect(r.status, 'up-to-date');
      expect(r.ghLog.where((l) => l.contains('run rerun')), isEmpty);
    });

    test(
      'private package (publish_to: none) -> green no-op before any queries',
      () {
        final r = runVerify('private', publishToNone: true);
        expect(r.exitCode, 0, reason: r.output);
        expect(r.status, 'private');
        expect(r.ghLog, isEmpty, reason: 'nothing to verify on pub.dev');
      },
    );

    test(
      'gh-1522: no v* tags on the remote -> up-to-date no-op, never an alarm',
      () {
        // The tag IS the version under test (gh-1522) — with no remote tag
        // nothing has ever been released: the script no-ops, and must not
        // touch gh (no runs to classify) or curl (nothing to compare).
        final r = runVerify('no-tags', tagPresent: false);
        expect(r.exitCode, 0, reason: r.output);
        expect(r.status, 'up-to-date');
        expect(
          r.outputs['pubspec'],
          '',
          reason: 'no tag -> the kept pubspec= key is empty',
        );
        expect(r.errored, isFalse, reason: r.output);
        expect(r.ghLog, isEmpty);
      },
    );

    test(
      'a transient ls-remote failure fails OPEN: no tag read -> up-to-date',
      () {
        // The version derivation is a real `git ls-remote` — a transient
        // failure must read as «no tags» (up-to-date no-op), never an alarm.
        final r = runVerify('lsremote-transient', lsremoteFailFirst: true);
        expect(r.exitCode, 0, reason: r.output);
        expect(r.status, 'up-to-date');
        expect(r.errored, isFalse, reason: r.output);
        expect(r.ghLog, isEmpty);
      },
    );

    test('E2: only the LATEST remote tag is evaluated', () {
      final r = runVerify(
        'e2-current-tag-only',
        staleTags: ['0.1.495', '0.1.496'],
      );
      expect(r.inFlight, isTrue, reason: r.output);
      final branches = r.ghLog
          .map((l) => RegExp(r'--branch (\S+)').firstMatch(l)?.group(1))
          .whereType<String>()
          .toSet();
      expect(branches, {
        'v0.1.497',
      }, reason: 'stale older tags are out of scope (E2)');
      expect(
        r.outputs['pubspec'],
        '0.1.497',
        reason:
            'the version under test is the latest tag, never the '
            '0.0.0-dev pubspec',
      );
    });
  });

  // ── AC1 — the report job files nothing for a release-in-flight leg ───────
  group('AC1 — report job files nothing for a release-in-flight leg', () {
    test(
      'pubdev green + release-in-flight override -> no issue lifecycle action',
      () {
        final r = runReport('in-flight');
        expect(r.exitCode, 0, reason: r.output);
        expect(
          r.ghLog.where((l) => l.contains('issue create')),
          isEmpty,
          reason: 'a release in flight is not a failure',
        );
        expect(r.ghLog.where((l) => l.contains('issue comment')), isEmpty);
        expect(r.summary, contains('skipped: release in flight'));
        expect(r.output, isNot(contains('::error::')));
      },
    );

    test('gh-3195: pubdev green + publish-gate-held override -> no issue '
        'lifecycle action, rendered as a skip', () {
      final r = runReport('gate-held', pubdevStatus: 'publish-gate-held');
      expect(r.exitCode, 0, reason: r.output);
      expect(
        r.ghLog.where((l) => l.contains('issue create')),
        isEmpty,
        reason:
            'the gate hold is BY DESIGN — the open ci-red blocker issue '
            'is the single tracker (gh-2872 AC5), none filed here',
      );
      expect(r.ghLog.where((l) => l.contains('issue comment')), isEmpty);
      expect(
        r.ghLog.where((l) => l.contains('issue close')),
        isEmpty,
        reason: 'pub.dev is genuinely stale — nothing is closed either',
      );
      expect(r.summary, contains('skipped: publication held'));
      expect(r.output, isNot(contains('::error::')));
    });
  });

  // ── wiring — the workflows must actually use the hardened paths ──────────
  group('wiring — workflows route through the hardened scripts', () {
    test('daily-publish.yml pubdev check calls verify_pubdev_release.sh', () {
      final daily = read('.github/workflows/daily-publish.yml');
      expect(
        daily,
        contains('scripts/verify_pubdev_release.sh'),
        reason: 'the check step must run the extracted, tested script',
      );
      expect(
        daily,
        contains('Verify pub.dev serves the pubspec version'),
        reason: 'the step name stays (log-excerpt correlation keys on it)',
      );
    });

    test('verify script default grace is 15 min (AC1 suggestion)', () {
      expect(
        read('scripts/verify_pubdev_release.sh'),
        contains('RELEASE_FLIGHT_GRACE_SECS:-900'),
      );
    });

    test(
      'gh-1522: ci.yml has NO release-tag job; the tag-only flow needs none',
      () {
        final ci = read('.github/workflows/ci.yml');
        expect(
          ci,
          isNot(contains('release-tag')),
          reason:
              'the release-tag job (and scripts/tag_release.sh) retired with '
              'the file-bump flow — auto_release.sh cuts the tag directly',
        );
        expect(
          ci,
          isNot(contains('tag_release.sh')),
          reason: 'the script is deleted from the repo',
        );
      },
    );

    test('#1368: publish gates on dart_ok and PUSH-event tags only', () {
      final ci = read('.github/workflows/ci.yml');
      expect(
        ci,
        contains(
          "!cancelled() && needs.quality-gate.outputs.dart_ok == 'true' &&",
        ),
        reason: 'a red native/PTY leg must never block the Dart publish',
      );
      expect(
        ci,
        contains("needs.integration.result == 'success' &&"),
        reason: 'the Provider smoke stays a hard publish gate (#551)',
      );
      expect(
        ci,
        isNot(
          contains(
            "(github.event_name == 'release' && startsWith(github.ref, 'refs/tags/v')))",
          ),
        ),
        reason:
            'the release arm is gone — pub.dev OIDC accepts push/workflow_'
            'dispatch events only; its attempts were the exit-65 failures',
      );
    });

    test(
      '#1368: quality-gate exports dart_ok; platform legs cannot redden it',
      () {
        final ci = read('.github/workflows/ci.yml');
        expect(
          ci,
          contains('dart_ok: \${{ steps.gate.outputs.dart_ok }}'),
          reason: 'publish consumes the output',
        );
        // The gate verdicts (review-thread fix on #1370): package legs feed
        // dart_blocker (dart_ok + aggregate), platform legs feed ONLY
        // platform_red (aggregate) — and dart_ok is exported BEFORE the fail
        // so it is always 'true'/'false', never ''.
        expect(
          ci,
          contains('platform_red=false'),
          reason: 'platform reds are tracked separately from dart_ok',
        );
        expect(
          ci,
          contains(
            'if [ -n "\$dart_blocker" ]; then dart_ok=false; else dart_ok=true; fi',
          ),
          reason: 'the export is explicit and precedes the aggregate fails',
        );
        // The exclusion list inside the gate step: the full platform case
        // pattern, verbatim. installer-portability rides the SAME class
        // (gh-1596 REG-1/REG-2: a red dash/busybox/bash leg blocks the
        // MERGE via the aggregate, never the pure-Dart publish).
        expect(
          ci,
          contains(
            'build-web|build-android|build-ios|build-macos|fa-aot-build|'
            'installer-verify|install-pin-gate|cube-kernel-live|'
            'cli-visual-settings|pty-integration-linux|pty-coverage-gate|'
            'pty-visual|flutter-app-lock-smoke|flutter-app-goldens|'
            'installer-portability|'
            'office-addin-suite|extension-size-gate|app-size-projection)',
          ),
          reason:
              'every platform/native/PTY leg must be publish-exempt — '
              'flutter-app-lock-smoke included (#1267 N2: a red lockfile '
              'smoke release build blocks the merge via the aggregate, '
              'never the publish), gh-1596 adds installer-portability '
              'and gh-1659 the office-addin suite to the same '
              'publish-exempt class, gh-1684 AC3 the extension size gate '
              '(a zip-size red blocks the merge, never the publish), '
              'gh-2918 the PR-time size projection',
        );
      },
    );

    test(
      '#1368: the Provider smoke runs off dart_ok, not the aggregate result',
      () {
        final ci = read('.github/workflows/ci.yml');
        expect(
          ci,
          contains(
            "!cancelled() && needs.quality-gate.outputs.dart_ok != 'false' &&",
          ),
          reason:
              'a platform-only red must not transitively skip the smoke and '
              'with it the publish',
        );
      },
    );

    test('#1368: report renders release-in-flight as a skip, never ✅', () {
      final report = read('scripts/daily_publish_report.sh');
      expect(report, contains('release-in-flight'));
      expect(report, contains('skipped: release in flight'));
      expect(
        report,
        contains('== "skipped:"*'),
        reason:
            'the neutral-skip override must downgrade ✅ to ⏭️ and '
            'keep the leg issue open',
      );
      expect(report, contains('outcome unobserved'));
    });

    test('report script renders the release-in-flight override neutrally', () {
      final report = read('scripts/daily_publish_report.sh');
      expect(report, contains('release-in-flight'));
      expect(report, contains('skipped: release in flight'));
    });

    test('plan job change detection runs the extracted, tested script', () {
      final daily = read('.github/workflows/daily-publish.yml');
      expect(
        daily,
        contains('scripts/daily_plan.sh'),
        reason:
            'the plan gate (baseline + gh-1192 release-unresolved re-arm) '
            'must be the shell-harness tested script, not inline drift',
      );
      expect(
        daily,
        contains('Detect main movement and derive versions'),
        reason: 'the step name stays (log-excerpt correlation keys on it)',
      );
    });
  });

  // ── review thread 1 — the release-unresolved re-arm ──────────────────────
  // A release-in-flight pubdev leg exits 0, so that daily goes GREEN and
  // becomes the plan job's new baseline AT THE TAG'S sha. If main then
  // stays quiet, every later daily would skip all legs — AC1's «the next
  // scheduled daily re-verifies» and the failed-run `rerun --failed`
  // recovery would stall until an unrelated push. The gate must therefore
  // force the legs while the LATEST TAG's version is not served by pub.dev
  // (gh-1522: the tag is the single source of truth, never the pubspec).
  group('plan gate — re-arms the daily while a release is unresolved', () {
    test(
      'main moved since the last green daily -> legs run, pub.dev not consulted',
      () {
        final r = runPlan('main-moved', lastGreen: 'older');
        expect(r.exitCode, 0, reason: r.output);
        expect(r.changed, isTrue, reason: r.output);
        expect(
          r.curlLog,
          isEmpty,
          reason: 'the baseline decision already forces the legs',
        );
      },
    );

    test(
      'main quiet + pub.dev serves the latest tag version -> all legs skip (unchanged)',
      () {
        final r = runPlan('quiet-served', lastGreen: 'head');
        expect(r.exitCode, 0, reason: r.output);
        expect(r.changed, isFalse, reason: r.output);
        expect(r.outputs['latest_tag'], 'v0.1.497');
        expect(r.outputs['next_tag'], 'v0.1.498');
        expect(
          r.outputs['pubspec_version'],
          '0.1.497',
          reason:
              'gh-1522: the kept key name now carries the LATEST TAG '
              'version, not a pubspec read',
        );
      },
    );

    test(
      'main quiet + pub.dev BEHIND the latest tag (release-in-flight green '
      'became the baseline) -> re-armed: changed=true, next daily re-verifies',
      () {
        final r = runPlan(
          'quiet-release-unresolved',
          lastGreen: 'head',
          servedVersion: '0.1.496',
        );
        expect(r.exitCode, 0, reason: r.output);
        expect(
          r.changed,
          isTrue,
          reason: 'AC1 re-verification must not stall on a quiet main',
        );
        expect(r.output, contains('release unresolved'));
        expect(r.outputs['latest_tag'], 'v0.1.497');
        expect(
          r.outputs['next_tag'],
          'v0.1.498',
          reason: 'version derivation still runs after the re-arm',
        );
        expect(r.outputs['pubspec_version'], '0.1.497');
      },
    );

    test('gh-1522: no tags at all -> no re-arm (changed stays false)', () {
      // Nothing has ever been released — main movement is the only re-arm
      // trigger, and a first release IS main movement, so the baseline
      // cannot skip it.
      final r = runPlan(
        'no-tags',
        tagPresent: false,
        lastGreen: 'head',
        servedVersion: '0.1.496',
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.changed, isFalse, reason: r.output);
      expect(
        r.curlLog,
        isEmpty,
        reason: 'with no tag the re-arm read is skipped entirely',
      );
      expect(r.outputs['latest_tag'], 'none');
      expect(
        r.outputs['next_tag'],
        'v0.1.0',
        reason: 'the first tag the auto-release will cut',
      );
      expect(
        r.outputs['pubspec_version'],
        '',
        reason:
            r'`echo "pubspec_version=${latest_tag#v}"` with an empty '
            'tag prints the empty value',
      );
    });

    test(
      'pub.dev read fails -> fail OPEN: the baseline skip stands, exit 0',
      () {
        final r = runPlan('api-down', lastGreen: 'head', pubdevApiDown: true);
        expect(r.exitCode, 0, reason: r.output);
        expect(
          r.changed,
          isFalse,
          reason: 'an API outage must not force daily legs by itself',
        );
      },
    );

    test('FORCE=true forces the legs without consulting pub.dev', () {
      final r = runPlan('forced', lastGreen: 'head', force: true);
      expect(r.exitCode, 0, reason: r.output);
      expect(r.changed, isTrue, reason: r.output);
      expect(
        r.curlLog,
        isEmpty,
        reason: 'FORCE short-circuits before the re-arm',
      );
    });

    test(
      'no green all-legs daily recorded -> legs run (first-run path unchanged)',
      () {
        final r = runPlan('first-run', lastGreen: null);
        expect(r.exitCode, 0, reason: r.output);
        expect(r.changed, isTrue, reason: r.output);
        expect(r.curlLog, isEmpty);
      },
    );
  });

  // ── review thread 3 — the fixture must not swallow unknown gh calls ──────
  group('fixture hygiene — the gh stub fails loudly on unexpected commands', () {
    late Directory dir;
    late StubEnv stub;
    setUp(() {
      dir = Directory(
        '${_fixtureRoot.path}/stub-strict-${DateTime.now().microsecondsSinceEpoch}',
      )..createSync(recursive: true);
      stub = _installStubs(dir.path);
    });

    Map<String, String> stubEnv() => {
      'GH_STUB_DIR': dir.path,
      'GH_LOG_FILE': '${dir.path}/gh.log',
    };

    test('an unknown subcommand exits non-zero with a loud stderr', () {
      // `gh api` is KNOWN now (gh-2830: the verdict gate reads
      // check-runs) — drift is probed with a still-unknown subcommand.
      final r = Process.runSync('${stub.bin}/gh', [
        'secrets',
        'list',
      ], environment: stubEnv());
      expect(r.exitCode, isNot(0), reason: 'script drift must turn red');
      expect(r.stderr, contains('unexpected gh invocation'));
    });

    test('gh release create stays a quiet success (auto_release.sh path)', () {
      final r = Process.runSync('${stub.bin}/gh', [
        'release',
        'create',
        'v0.1.496',
        '--title',
        'v0.1.496',
        '--notes',
        'notes',
        '--latest',
        '--repo',
        'OWNER/REPO',
      ], environment: stubEnv());
      expect(r.exitCode, 0, reason: r.stderr);
    });

    test('the known subcommands still answer (no over-tightening)', () {
      File(
        '${dir.path}/runs-v1.json',
      ).writeAsStringSync('[{"databaseId":7,"status":"queued"}]');
      final list = Process.runSync('${stub.bin}/gh', [
        'run',
        'list',
        '--branch',
        'v1',
        '--jq',
        '.[0].databaseId',
      ], environment: stubEnv());
      expect(list.exitCode, 0, reason: list.stderr);
      expect(list.stdout.trim(), '7');
      final label = Process.runSync('${stub.bin}/gh', [
        'label',
        'create',
        'daily-publish',
      ], environment: stubEnv());
      expect(label.exitCode, 0, reason: label.stderr);
    });
  });
}
