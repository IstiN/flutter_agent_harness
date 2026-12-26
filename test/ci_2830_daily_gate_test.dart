// gh-2830 — T3 (daily plan verdict gate + head_sha export) and T4
// (dispatch_and_watch.sh --adopt-if-matching / --expect-sha).
//
// IT-red-head-daily-6 (AC3): a plan on a RED head ⇒ changed=false ⇒ zero
// legs, run green-neutral, loud notice — the exact shape of run
// 51730746141 (three legs dispatched from a red head) after the fix.
// AC8: daily_plan.sh exports head_sha so every leg can pass -f sha=<sha>
// and the children can assert freshness.
// AC7/IT-adopt-not-dispatch-7: an in-flight matching child ⇒ ADOPT-WATCH
// (no `gh workflow run`, read-only), NEVER a second dispatch, NEVER a
// cancel — including when the LEG itself is TERMed (the gh-1903 orphan
// cancel path must refuse for adopted children: we did not create them).
import 'dart:io';

import 'package:test/test.dart';

final _root = Directory.systemTemp.createTempSync('ci-2830-daily-');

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

void _git(List<String> args, {String? cwd}) {
  final r = Process.runSync(_realGit, args, workingDirectory: cwd);
  if (r.exitCode != 0) fail('fixture git $args failed: ${r.stderr}');
}

String _gitOut(List<String> args, {String? cwd}) {
  final r = Process.runSync(_realGit, args, workingDirectory: cwd);
  if (r.exitCode != 0) fail('fixture git $args failed: ${r.stderr}');
  return r.stdout.toString().trim();
}

String _isoIn(int seconds) => DateTime.fromMillisecondsSinceEpoch(
  DateTime.now().millisecondsSinceEpoch + seconds * 1000,
  isUtc: true,
).toIso8601String().replaceAll(RegExp(r'\.\d+Z$'), 'Z');

class Fixture {
  final String dir;
  final String bin;
  final String stubDir;
  final String job;
  final String headSha;
  Fixture(this.dir, this.bin, this.stubDir, this.job, this.headSha);
}

/// origin + seed (one commit on main) + a FULL job clone + gh/curl stubs.
Fixture _fixture(String name, {List<Map<String, Object?>> runs = const []}) {
  final dir = Directory(
    '${_root.path}/$name-${DateTime.now().microsecondsSinceEpoch}',
  )..createSync(recursive: true);
  final origin = '${dir.path}/origin.git';
  final seed = '${dir.path}/seed';
  final job = '${dir.path}/job';
  final bin = Directory('${dir.path}/bin')..createSync();
  final stubDir = dir.path;

  _git(['init', '-q', '--bare', '-b', 'main', origin], cwd: dir.path);
  _git(['clone', '-q', origin, seed], cwd: dir.path);
  _git(['config', 'user.email', 't@t'], cwd: seed);
  _git(['config', 'user.name', 't'], cwd: seed);
  File(
    '$seed/pubspec.yaml',
  ).writeAsStringSync('name: demo\nversion: 0.0.0-dev\n');
  _git(['add', '-A'], cwd: seed);
  _git(['commit', '-q', '-m', 'seed'], cwd: seed);
  _git(['tag', '-a', 'v0.1.500', '-m', 'Release v0.1.500'], cwd: seed);
  _git(['push', '-q', 'origin', 'main', 'refs/tags/v0.1.500'], cwd: seed);
  final headSha = _gitOut(['rev-parse', 'HEAD'], cwd: seed);
  _git(['clone', '-q', origin, job], cwd: dir.path);

  File('${bin.path}/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
mkdir -p "$GH_STUB_DIR"
{ printf 'gh'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "$GH_STUB_DIR/gh.log"
jq_expr=""; prev=""
for arg in "$@"; do [ "$prev" = "--jq" ] && jq_expr="$arg"; prev="$arg"; done
apply_jq() { if [ -n "$jq_expr" ]; then jq -r "$jq_expr" 2>/dev/null; else cat; fi; }
case "$1 $2" in
  "run list"*)
    # list-hold present: block this invocation (bounded 30s) until the
    # file is removed — the parked-call trick from dispatch_watch_test
    # #2326: the TERM trap dispatches when the parked child exits, so the
    # handler provably runs while the watcher is inside the APPEAR window.
    if [ -f "$GH_STUB_DIR/list-hold" ]; then
      held=0
      while [ "$held" -lt 300 ] && [ -f "$GH_STUB_DIR/list-hold" ]; do
        sleep 0.1
        held=$((held + 1))
      done
    fi
    # runs.json is NDJSON (one row per line) so DW_STUB_DISPATCH_ROW can
    # append a dispatched run; slurp into an array for the --jq selects.
    if [ -f "$GH_STUB_DIR/runs.json" ]; then
      jq -sr "$jq_expr" < "$GH_STUB_DIR/runs.json" 2>/dev/null
    else
      echo '[]' | apply_jq
    fi
    exit 0 ;;
  "run view"*)
    if [ -f "$GH_STUB_DIR/run-view.json" ]; then apply_jq < "$GH_STUB_DIR/run-view.json"; else echo '{"status":"completed","conclusion":"success","jobs":[]}' | apply_jq; fi
    exit 0 ;;
  "workflow run")
    echo "gh $*" >> "$GH_STUB_DIR/dispatch.log"
    if [ -n "${DW_STUB_DISPATCH_ROW:-}" ]; then
      printf '%s\n' "$DW_STUB_DISPATCH_ROW" >> "$GH_STUB_DIR/runs.json"
    fi
    exit 0 ;;
  "run cancel")
    echo "gh $*" >> "$GH_STUB_DIR/cancel.log"
    exit 0 ;;
  "api "*)
    if [ -f "$GH_STUB_DIR/api-fail" ]; then
      echo "gh: API failure (fixture)" >&2
      exit 1
    fi
    for arg in "$@"; do
      case "$arg" in
        *check-runs*) apply_jq < "$GH_STUB_DIR/check-runs.json"; exit 0 ;;
      esac
    done
    echo '[]' | apply_jq
    exit 0 ;;
  "issue create") echo "gh $*" >> "$GH_STUB_DIR/issue-created.log"; exit 0 ;;
  "issue list") apply_jq < /dev/null; exit 0 ;;
  "label create") exit 0 ;;
esac
echo "gh: unexpected invocation: $*" >&2
exit 1
''');
  File('${bin.path}/curl').writeAsStringSync(r'''
#!/usr/bin/env bash
if [ -f "$GH_STUB_DIR/curl-fail" ]; then
  echo "curl: simulated pub.dev API failure" >&2
  exit 1
fi
cat "$GH_STUB_DIR/pubdev.json"
''');
  for (final f in ['gh', 'curl']) {
    Process.runSync('chmod', ['+x', '${bin.path}/$f']);
  }
  File(
    '${bin.path}/git',
  ).writeAsStringSync('#!/usr/bin/env bash\nexec "\$FA_REAL_GIT" "\$@"\n');
  Process.runSync('chmod', ['+x', '${bin.path}/git']);

  File(
    '$stubDir/pubdev.json',
  ).writeAsStringSync('{"latest":{"version":"0.1.500"}}');
  final buf = StringBuffer();
  for (final r in runs) {
    String j(Object? v) =>
        v == null ? 'null' : (v is int ? '$v' : (v is bool ? '$v' : '"$v"'));
    buf.writeln(
      '{"databaseId": ${j(r["databaseId"])}, "createdAt": "${r["createdAt"]}", "displayTitle": ${j(r["displayTitle"])}, "headSha": ${j(r["headSha"])}, "status": ${j(r["status"])}, "event": ${j(r["event"] ?? "workflow_dispatch")}, "conclusion": ${j(r["conclusion"])}}',
    );
  }
  File('$stubDir/runs.json').writeAsStringSync(buf.toString());

  return Fixture(dir.path, bin.path, stubDir, job, headSha);
}

Map<String, String> _parseOutputs(String path) {
  final out = <String, String>{};
  for (final line in File(path).readAsLinesSync()) {
    final i = line.indexOf('=');
    if (i > 0) out[line.substring(0, i)] = line.substring(i + 1);
  }
  return out;
}

Map<String, Object?> _runPlan(
  Fixture f, {
  bool alarm = false,
  bool force = false,
}) {
  final outPath = '${f.dir}/github_output';
  final checkRuns = File('${f.stubDir}/check-runs.json');
  final env = <String, String>{
    'PATH': '${f.bin}:${Platform.environment['PATH'] ?? ''}',
    'FA_REAL_GIT': _realGit,
    'GITHUB_REPOSITORY': 'OWNER/REPO',
    'GH_TOKEN': 'stub',
    'GH_STUB_DIR': f.stubDir,
    'GITHUB_OUTPUT': outPath,
    if (alarm) 'PUBLISH_GATE_ALARM': '1',
    if (force) 'FORCE': 'true',
  };
  final r = Process.runSync(
    'bash',
    ['${Directory.current.path}/scripts/daily_plan.sh'],
    workingDirectory: f.job,
    environment: env,
  );
  return {
    'exit': r.exitCode,
    'output': '${r.stdout}\n${r.stderr}',
    'outputs': outPath.isNotEmpty && File(outPath).existsSync()
        ? _parseOutputs(outPath)
        : <String, String>{},
    'ghLog': File('${f.stubDir}/gh.log').existsSync()
        ? File('${f.stubDir}/gh.log').readAsLinesSync()
        : <String>[],
    'issues': File('${f.stubDir}/issue-created.log').existsSync()
        ? File('${f.stubDir}/issue-created.log').readAsLinesSync()
        : <String>[],
    'checkRunsMarker': checkRuns.path,
  };
}

void _writeCheckRuns(
  Fixture f,
  String name,
  String status,
  Object? conclusion,
  int id,
) {
  File('${f.stubDir}/check-runs.json').writeAsStringSync(
    '{"total_count": 1, "check_runs": [{"id": $id, "name": "$name", "status": "$status", "conclusion": ${conclusion == null ? "null" : "\"$conclusion\""}}]}',
  );
}

void main() {
  group('daily_plan.sh — the verdict gate on the head (AC3/AC8)', () {
    test(
      'RED head ⇒ changed=false (zero legs), verdict=red, head_sha exported',
      () {
        final f = _fixture(
          'red-head',
          runs: [
            {
              'databaseId': 1,
              'createdAt': _isoIn(-600),
              'displayTitle': 'Daily',
              'headSha': '0000000000000000000000000000000000000000',
              'status': 'completed',
              'event': 'schedule',
              'conclusion': 'success',
            },
          ],
        );
        _writeCheckRuns(f, 'Quality gate', 'completed', 'failure', 101);
        final r = _runPlan(f);
        expect(r['exit'], 0, reason: '${r['output']}');
        final o = r['outputs'] as Map<String, String>;
        expect(
          o['changed'],
          'false',
          reason: 'zero legs dispatch from a red head',
        );
        expect(o['verdict'], 'red');
        expect(
          o['head_sha'],
          f.headSha,
          reason: 'AC8: legs pass -f sha=<head_sha>',
        );
        expect(r['output'], contains('verdict gate'));
        expect(r['output'], contains('red'));
      },
    );

    test(
      'PENDING head (no check runs yet) ⇒ changed=false, verdict=pending',
      () {
        final f = _fixture('pending-head');
        final r = _runPlan(f);
        final o = r['outputs'] as Map<String, String>;
        expect(o['changed'], 'false');
        expect(o['verdict'], 'pending');
        expect(o['head_sha'], f.headSha);
      },
    );

    test(
      'UNKNOWN head (API error) ⇒ changed=false + the dedup [publish-gate] issue',
      () {
        final f = _fixture('unknown-head');
        File('${f.stubDir}/api-fail').writeAsStringSync('1');
        final r = _runPlan(f, alarm: true);
        final o = r['outputs'] as Map<String, String>;
        expect(o['changed'], 'false');
        expect(o['verdict'], 'unknown');
        expect(
          (r['issues'] as List<String>)
              .where((l) => l.contains('issue create'))
              .length,
          1,
          reason: 'never silent (AC10) — exactly one create invocation',
        );
      },
    );

    test('GREEN head + moved baseline ⇒ changed=true (the normal dispatch path)', () {
      final f = _fixture(
        'green-moved',
        runs: [
          {
            'databaseId': 2,
            'createdAt': _isoIn(-86400),
            'displayTitle': 'Daily',
            'headSha': '0000000000000000000000000000000000000000',
            'status': 'completed',
            'event': 'schedule',
            'conclusion': 'success',
          },
        ],
      );
      File('${f.stubDir}/check-runs.json').writeAsStringSync(
        '{"total_count": 3, "check_runs": ['
        '{"id": 201, "name": "Quality gate", "status": "completed", "conclusion": "success"},'
        '{"id": 202, "name": "JS engine integration (quickjs-ng)", "status": "completed", "conclusion": "skipped"},'
        '{"id": 203, "name": "Binaries smoke gate", "status": "completed", "conclusion": "skipped"}]}',
      );
      final r = _runPlan(f);
      final o = r['outputs'] as Map<String, String>;
      expect(o['changed'], 'true', reason: r['output'].toString());
      expect(o['verdict'], 'green');
      expect(o['head_sha'], f.headSha);
      expect(o['next_tag'], 'v0.1.501');
    });

    test(
      'GREEN head + baseline at head ⇒ changed=false (the #159 skip, unchanged)',
      () {
        final f = _fixture(
          'green-same',
          runs: [
            {
              'databaseId': 3,
              'createdAt': _isoIn(-600),
              'displayTitle': 'Daily',
              'headSha': 'PLACEHOLDER',
              'status': 'completed',
              'event': 'schedule',
              'conclusion': 'success',
            },
          ],
        );
        // Baseline row must carry the ACTUAL head — patch it in place.
        final runsFile = File('${f.stubDir}/runs.json');
        runsFile.writeAsStringSync(
          runsFile.readAsStringSync().replaceAll('PLACEHOLDER', f.headSha),
        );
        File('${f.stubDir}/check-runs.json').writeAsStringSync(
          '{"total_count": 3, "check_runs": ['
          '{"id": 301, "name": "Quality gate", "status": "completed", "conclusion": "success"},'
          '{"id": 302, "name": "JS engine integration (quickjs-ng)", "status": "completed", "conclusion": "skipped"},'
          '{"id": 303, "name": "Binaries smoke gate", "status": "completed", "conclusion": "skipped"}]}',
        );
        final r = _runPlan(f);
        final o = r['outputs'] as Map<String, String>;
        expect(o['changed'], 'false', reason: r['output'].toString());
        expect(o['verdict'], 'green');
      },
    );
  });

  group('dispatch_and_watch.sh — adopt-if-matching (AC7/E4)', () {
    final title = 'build-mobile (none/all)';

    test(
      'in-flight matching child ⇒ ADOPT (no dispatch, no cancel), run id exported',
      () {
        final f = _fixture(
          'adopt-flight',
          runs: [
            {
              'databaseId': 77,
              'createdAt': _isoIn(-600),
              'displayTitle': title,
              'headSha': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
              'status': 'in_progress',
              'event': 'workflow_dispatch',
              'conclusion': null,
            },
          ],
        );
        final outId = '${f.dir}/run-id.txt';
        final r = Process.runSync(
          'bash',
          [
            '${Directory.current.path}/scripts/dispatch_and_watch.sh',
            'build-mobile.yml',
            '--repo',
            'OWNER/REPO',
            '--ref',
            'main',
            '--title',
            title,
            '--adopt-if-matching',
            '--expect-sha',
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            '--out-run-id',
            outId,
            '-f',
            'android_content=none',
            '-f',
            'ios_content=all',
          ],
          environment: {
            'PATH': '${f.bin}:${Platform.environment['PATH'] ?? ''}',
            'GH_STUB_DIR': f.stubDir,
            'GH_TOKEN': 'stub',
            'DW_POLL_SECONDS': '1',
            'DW_APPEAR_POLL_SECONDS': '1',
          },
        );
        expect(
          r.exitCode,
          0,
          reason: r.stdout.toString() + r.stderr.toString(),
        );
        expect(File(outId).readAsStringSync().trim(), '77');
        final log = File('${f.stubDir}/gh.log').readAsLinesSync();
        expect(
          log.where((l) => l.contains('workflow run')),
          isEmpty,
          reason: 'never a second dispatch (AC7)',
        );
        expect(r.stdout.toString(), contains('adopt'));
      },
    );

    test(
      'a pre-existing in-flight child older than any floor is still adopted',
      () {
        final f = _fixture(
          'adopt-old',
          runs: [
            {
              'databaseId': 78,
              'createdAt': _isoIn(-3600),
              'displayTitle': title,
              'headSha': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
              'status': 'queued',
              'event': 'workflow_dispatch',
              'conclusion': null,
            },
          ],
        );
        final outId = '${f.dir}/run-id.txt';
        final r = Process.runSync(
          'bash',
          [
            '${Directory.current.path}/scripts/dispatch_and_watch.sh',
            'build-mobile.yml',
            '--repo',
            'OWNER/REPO',
            '--ref',
            'main',
            '--title',
            title,
            '--adopt-if-matching',
            '--expect-sha',
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            '--out-run-id',
            outId,
          ],
          environment: {
            'PATH': '${f.bin}:${Platform.environment['PATH'] ?? ''}',
            'GH_STUB_DIR': f.stubDir,
            'GH_TOKEN': 'stub',
            'DW_POLL_SECONDS': '1',
          },
        );
        expect(r.exitCode, 0, reason: r.stdout.toString());
        expect(
          File(outId).readAsStringSync().trim(),
          '78',
          reason:
              'E4: the whole point of adopt is the already-running producer',
        );
      },
    );

    test('no in-flight match ⇒ dispatch as before, correlation unchanged', () {
      final f = _fixture(
        'no-adopt',
        runs: [
          {
            'databaseId': 79,
            'createdAt': _isoIn(-600),
            'displayTitle': title,
            'headSha': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            'status': 'completed',
            'event': 'workflow_dispatch',
            'conclusion': 'success',
          },
        ],
      );
      File('${f.stubDir}/run-view.json').writeAsStringSync(
        '{"status":"completed","conclusion":"success","jobs":[]}',
      );
      final outId = '${f.dir}/run-id.txt';
      final r = Process.runSync(
        'bash',
        [
          '${Directory.current.path}/scripts/dispatch_and_watch.sh',
          'build-mobile.yml',
          '--repo',
          'OWNER/REPO',
          '--ref',
          'main',
          '--title',
          title,
          '--adopt-if-matching',
          '--expect-sha',
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          '--out-run-id',
          outId,
          '-f',
          'android_content=none',
        ],
        environment: {
          'PATH': '${f.bin}:${Platform.environment['PATH'] ?? ''}',
          'GH_STUB_DIR': f.stubDir,
          'GH_TOKEN': 'stub',
          'DW_POLL_SECONDS': '1',
          'DW_APPEAR_POLL_SECONDS': '1',
          // The stub appends this row when `workflow run` fires, simulating
          // the freshly dispatched run appearing in the list.
          'DW_STUB_DISPATCH_ROW':
              '{"databaseId": 80, "createdAt": "${_isoIn(5)}", "displayTitle": "$title", "headSha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "status": "completed", "event": "workflow_dispatch", "conclusion": "success"}',
        },
      );
      expect(r.exitCode, 0, reason: r.stdout.toString() + r.stderr.toString());
      final log = File('${f.stubDir}/gh.log').readAsLinesSync();
      expect(
        log.where((l) => l.contains('workflow run')),
        hasLength(1),
        reason: 'no match ⇒ the dispatch happens',
      );
      expect(
        File(outId).readAsStringSync().trim(),
        '80',
        reason: 'correlation takes OUR newly dispatched run',
      );
    });

    test(
      'adopted child + leg TERM ⇒ NO cancel (gh-1903 path refuses for adopted runs)',
      () async {
        final f = _fixture(
          'adopt-term',
          runs: [
            {
              'databaseId': 81,
              'createdAt': _isoIn(-600),
              'displayTitle': title,
              'headSha': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
              'status': 'in_progress',
              'event': 'workflow_dispatch',
              'conclusion': null,
            },
          ],
        );
        File('${f.stubDir}/run-view.json').writeAsStringSync(
          '{"status":"in_progress","conclusion":null,"jobs":[]}',
        );
        final env = {
          'PATH': '${f.bin}:${Platform.environment['PATH'] ?? ''}',
          'GH_STUB_DIR': f.stubDir,
          'GH_TOKEN': 'stub',
          'DW_POLL_SECONDS': '1',
        };
        final p = await Process.start('bash', [
          '${Directory.current.path}/scripts/dispatch_and_watch.sh',
          'build-mobile.yml',
          '--repo',
          'OWNER/REPO',
          '--ref',
          'main',
          '--title',
          title,
          '--adopt-if-matching',
          '--expect-sha',
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        ], environment: env);
        final stdoutBuf = StringBuffer();
        final stderrBuf = StringBuffer();
        p.stdout
            .transform(const SystemEncoding().decoder)
            .listen(stdoutBuf.write);
        p.stderr
            .transform(const SystemEncoding().decoder)
            .listen(stderrBuf.write);
        await Future<void>.delayed(const Duration(seconds: 3));
        p.kill(ProcessSignal.sigterm);
        final code = await p.exitCode.timeout(const Duration(seconds: 15));
        expect(code, isNot(0), reason: 'a TERMed leg fails, loudly');
        final cancelLog = File('${f.stubDir}/cancel.log');
        expect(
          cancelLog.existsSync(),
          isFalse,
          reason: 'an adopted child is NEVER cancelled — we did not create it',
        );
        expect(
          stdoutBuf.toString(),
          contains('ADOPT'),
          reason: 'the leg adopt-watched the in-flight child',
        );
        expect(
          stderrBuf.toString(),
          contains('NOTHING to cancel'),
          reason: 'the orphan path refuses for adopted runs (AC7)',
        );
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    test('NON-adopted dispatch + leg TERM during the APPEAR window ⇒ the '
        'handler correlates the just-dispatched child and cancels it '
        '(gh-1903 containment covers the pre-correlation window)', () async {
      // PR-rework regression arm: the traps + backstop are installed
      // BEFORE the adopt-or-dispatch block, so a TERM landing while the
      // watcher is still correlating (the appear window) hits the
      // orphan handler — never the default disposition — and the
      // handler's one-shot find_run_id correlates the dispatched
      // child so a queued run is cancelled, never abandoned (gh-172).
      // The slow DW_APPEAR_POLL_SECONDS parks the watcher mid-window
      // with no gh call in flight: in the pre-rework order (dispatch
      // moved above the trap install) the same TERM silently
      // default-killed the shell — no handler, no cancel.
      final f = _fixture('appear-term', runs: const []);
      final env = {
        'PATH': '${f.bin}:${Platform.environment['PATH'] ?? ''}',
        'GH_STUB_DIR': f.stubDir,
        'GH_TOKEN': 'stub',
        'DW_POLL_SECONDS': '1',
        'DW_APPEAR_POLL_SECONDS': '1',
        // The dispatch appends run 82. The FIRST correlation call is
        // parked on list-hold: the watcher is provably inside the appear
        // window when the TERM lands, and bash dispatches the pending
        // signal when the parked gh child exits. In the pre-rework order
        // (dispatch moved above the trap install) NO trap existed at
        // that moment — the same TERM silently default-killed the shell:
        // no handler, no cancel, no error line.
        'DW_STUB_DISPATCH_ROW':
            '{"databaseId": 82, "createdAt": "${_isoIn(5)}", "displayTitle": "$title", "headSha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "status": "in_progress", "event": "workflow_dispatch", "conclusion": null}',
      };
      // Park the correlation: the watcher's first `run list` blocks.
      File('${f.stubDir}/list-hold').writeAsStringSync('1');
      final p = await Process.start('bash', [
        '${Directory.current.path}/scripts/dispatch_and_watch.sh',
        'build-mobile.yml',
        '--repo',
        'OWNER/REPO',
        '--ref',
        'main',
        '--title',
        title,
      ], environment: env);
      final stderrBuf = StringBuffer();
      p.stderr
          .transform(const SystemEncoding().decoder)
          .listen(stderrBuf.write);
      // Wait until the watcher dispatched (the row lands in runs.json)
      // AND its first correlation call is parked (gh.log shows one
      // `run list` that has not returned — the watcher is inside the
      // appear window, blocked on the hold).
      final runsFile = File('${f.stubDir}/runs.json');
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      var parked = false;
      while (DateTime.now().isBefore(deadline)) {
        final c = runsFile.existsSync() ? runsFile.readAsStringSync() : '';
        final log = File('${f.stubDir}/gh.log');
        final listedCount = log.existsSync()
            ? log.readAsLinesSync().where((l) => l.contains('run list')).length
            : 0;
        // The stub logs a `run list` line when the call STARTS; with the
        // hold present that call is the parked one. Give the watcher a
        // beat to reach the blocked read before judging it parked.
        if (c.contains('"databaseId": 82') && listedCount >= 1) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          parked = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        parked,
        isTrue,
        reason:
            'the watcher dispatched and its first correlation call is '
            'parked — genuinely inside the appear window',
      );
      p.kill(ProcessSignal.sigterm);
      // Release the parked call: bash dispatches the pending TERM when
      // this gh child exits — the trap must already be installed (the
      // pre-rework order installed it only AFTER correlation).
      File('${f.stubDir}/list-hold').deleteSync();
      final code = await p.exitCode.timeout(const Duration(seconds: 20));
      expect(code, isNot(0), reason: 'a TERMed leg fails, loudly');
      expect(
        stderrBuf.toString(),
        contains('leg terminated by TERM'),
        reason:
            'the HANDLER ran (the traps are installed before the '
            'dispatch — the default disposition would print nothing)',
      );
      final cancelLog = File('${f.stubDir}/cancel.log');
      expect(
        cancelLog.existsSync(),
        isTrue,
        reason:
            'the handler correlated the dispatched-but-uncorrelated child '
            '(one bounded find_run_id) and cancelled it — a queued run is '
            'never abandoned during the appear window (gh-172)',
      );
      expect(
        stderrBuf.toString(),
        contains('run 82'),
        reason: 'the cancel targeted OUR dispatched run',
      );
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
