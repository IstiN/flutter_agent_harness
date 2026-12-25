// gh-2830 — scripts/publish_claim_probe.sh + scripts/publish_gate.sh
// (AC6 claim probe, AC7/AC8 composition, AC10 force semantics, AC11/E10
// intent marker, E8 unknown-claim, E9 owner hotfix).
//
// Claim probe verdicts: claimed | in-flight | intent | unclaimed | unknown
//   * release-assets channel: every --asset name present on the tag's
//     release (the ci.yml:5916 windows-app precedent, generalized);
//     no release at all ⇒ unclaimed; other API errors ⇒ unknown.
//   * pubdev channel: pub.dev serves the version ⇒ claimed.
//   * workflow-run channel: a matching (workflow, displayTitle, headSha)
//     run — queued/in_progress ⇒ in-flight; success ⇒ claimed;
//     failed/canceled WITHIN INTENT_WINDOW_SECS (default 6h) ⇒ intent —
//     the killed-producer marker (AC11/E10: an orphan must never be
//     re-read as unclaimed); beyond the window ⇒ unclaimed (the next
//     daily retries). A run matching --self-run-id is excluded (a gate
//     probing its own workflow must not find itself).
//
// publish_gate.sh composes, in order:
//   1. freshness — --sha given and `git rev-parse HEAD` differs ⇒ skip,
//      `::notice::skipped — head moved`, exit 0 (AC8/E6);
//   2. verdict — ci_verdict_gate.sh on the actual HEAD; non-green ⇒ skip
//      (AC2; --alarm is passed through so unknown files the dedup'd
//      [publish-gate] issue);
//   3. claim — unless --force (AC10/E9: force bypasses the claim probe,
//      NEVER the verdict gate): claimed/in-flight/intent ⇒ skip green
//      with a notice naming the claim; unknown claim + green verdict ⇒
//      PROCEED with a ::warning:: (E8: the holder proceeds).
// Every skip arm exits 0 — the run stays green and explicit (AC2).
import 'dart:io';

import 'package:test/test.dart';

String read(String path) => File(path).readAsStringSync();

final _root = Directory.systemTemp.createTempSync('ci-2830-gate-');

class Stub {
  Stub(this.bin, this.stubDir, this.repo);
  final String bin;
  final String stubDir;
  final Directory repo;
}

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
  final r = Process.runSync(
    _realGit,
    args,
    workingDirectory: cwd,
    environment: {
      'GIT_AUTHOR_NAME': 't',
      'GIT_AUTHOR_EMAIL': 't@t',
      'GIT_COMMITTER_NAME': 't',
      'GIT_COMMITTER_EMAIL': 't@t',
    },
  );
  if (r.exitCode != 0) fail('fixture git $args failed: ${r.stderr}');
}

/// Fixture repo with one commit on main; returns its HEAD sha.
String _fixtureRepo(String dir) {
  final repo = Directory('${_root.path}/$dir')..createSync(recursive: true);
  _git(['init', '-q', '-b', 'main', '.'], cwd: repo.path);
  File('${repo.path}/f.txt').writeAsStringSync('one\n');
  _git(['add', '.'], cwd: repo.path);
  _git(['commit', '-q', '-m', 'one'], cwd: repo.path);
  return Process.runSync(_realGit, [
    'rev-parse',
    'HEAD',
  ], workingDirectory: repo.path).stdout.toString().trim();
}

Stub _installStubs(String dir, Directory repo) {
  final bin = Directory('${_root.path}/$dir-bin')..createSync(recursive: true);
  final stubDir = Directory('${_root.path}/$dir-stub')
    ..createSync(recursive: true);
  File('${bin.path}/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
mkdir -p "$GH_STUB_DIR"
echo "gh $*" >> "$GH_STUB_DIR/gh.log"
if [ -f "$GH_STUB_DIR/api-fail" ]; then
  echo "gh: API failure (fixture)" >&2
  exit 1
fi
jq_expr=""; prev=""
for arg in "$@"; do [ "$prev" = "--jq" ] && jq_expr="$arg"; prev="$arg"; done
apply_jq() { if [ -n "$jq_expr" ]; then jq -r "$jq_expr" 2>/dev/null; else cat; fi; }
case "$1 $2" in
  "release view"*)
    if [ -f "$GH_STUB_DIR/release-not-found" ]; then
      echo "gh: Not Found (HTTP 404)" >&2
      exit 1
    fi
    if [ -f "$GH_STUB_DIR/assets.txt" ]; then
      printf '{"assets": [%s]}\n' "$(awk '{printf "{\"name\": \"%s\"}, ", $0}' "$GH_STUB_DIR/assets.txt" | sed 's/, $//')" | apply_jq
    else
      echo '{"assets": []}' | apply_jq
    fi
    exit 0
    ;;
  "run list"*)
    if [ -f "$GH_STUB_DIR/runlist-fail" ]; then
      echo "gh: run list failure (fixture)" >&2
      exit 1
    fi
    if [ -f "$GH_STUB_DIR/runs.json" ]; then
      apply_jq < "$GH_STUB_DIR/runs.json"
    else
      echo '[]' | apply_jq
    fi
    exit 0
    ;;
  "api "*)
    for arg in "$@"; do
      case "$arg" in
        *check-runs*)
          if [ -f "$GH_STUB_DIR/check-runs.json" ]; then
            apply_jq < "$GH_STUB_DIR/check-runs.json"
          else
            echo '{"check_runs": []}' | apply_jq
          fi
          exit 0
          ;;
      esac
    done
    echo '[]'
    exit 0
    ;;
  "issue create")
    echo "gh $*" >> "$GH_STUB_DIR/issue-created.log"
    exit 0
    ;;
  "issue list")
    if [ -f "$GH_STUB_DIR/issues.json" ]; then apply_jq < "$GH_STUB_DIR/issues.json"; else echo '[]' | apply_jq; fi
    exit 0
    ;;
  "label create") exit 0 ;;
esac
echo "gh: unexpected invocation: $*" >&2
exit 1
''');
  File(
    '${bin.path}/git',
  ).writeAsStringSync('#!/usr/bin/env bash\nexec "\$FA_REAL_GIT" "\$@"\n');
  for (final f in ['gh', 'git']) {
    Process.runSync('chmod', ['+x', '${bin.path}/$f']);
  }
  return Stub(bin.path, stubDir.path, repo);
}

Map<String, String> _run(
  String script,
  List<String> args,
  Stub stub, {
  String? cwd,
}) {
  final env = <String, String>{
    'PATH': '${stub.bin}:${Platform.environment['PATH'] ?? ''}',
    'GH_STUB_DIR': stub.stubDir,
    'GITHUB_REPOSITORY': 'IstiN/flutter_agent_harness',
    'GH_TOKEN': 'fixture-token',
    'FA_REAL_GIT': _realGit,
  };
  final out = File('${stub.stubDir}/out.txt');
  // Absolute script path: cwd may be a fixture repo (the gate reads ITS
  // `git rev-parse HEAD`), which has no scripts/ of its own.
  final scriptPath = '${Directory.current.path}/scripts/$script';
  final r = Process.runSync(
    'bash',
    [scriptPath, ...args, '--out', out.path],
    environment: env,
    workingDirectory: cwd,
  );
  final fileContent = out.existsSync() ? out.readAsStringSync().trim() : '';
  final lines = r.stdout
      .toString()
      .trim()
      .split('\n')
      .where((l) => l.trim().isNotEmpty)
      .toList();
  String grab(String key) =>
      RegExp('$key=(\\S+)').firstMatch(fileContent)?.group(1) ?? '';
  return {
    'exit': '${r.exitCode}',
    'stdoutLast': lines.isEmpty ? '' : lines.last.trim(),
    'stdout': r.stdout.toString(),
    'stderr': r.stderr.toString(),
    'outPublish': grab('publish'),
    'outClaim': grab('claim'),
    'outVerdict': grab('verdict'),
    'outReason': grab('reason'),
  };
}

void _writeRuns(Stub stub, List<Map<String, Object?>> runs) {
  String j(Object? v) =>
      v == null ? 'null' : (v is int ? '$v' : (v is bool ? '$v' : '"$v"'));
  File('${stub.stubDir}/runs.json').writeAsStringSync(
    '[${runs.map((r) => '{"databaseId": ${j(r["databaseId"])}, "createdAt": "${r["createdAt"]}", "displayTitle": ${j(r["displayTitle"])}, "headSha": ${j(r["headSha"])}, "status": ${j(r["status"])}, "conclusion": ${j(r["conclusion"])}}').join(',')}]',
  );
}

String _isoAgo(int seconds) => DateTime.fromMillisecondsSinceEpoch(
  DateTime.now().millisecondsSinceEpoch - seconds * 1000,
  isUtc: true,
).toIso8601String().replaceAll('.000', 'Z');

/// All three required contexts satisfied (success) on the sha under test.
void _writeAllSuccess(Stub stub) {
  File('${stub.stubDir}/check-runs.json').writeAsStringSync(
    '{"total_count": 3, "check_runs": ['
    '{"id": 901, "name": "Quality gate", "status": "completed", "conclusion": "success"},'
    '{"id": 902, "name": "JS engine integration (quickjs-ng)", "status": "completed", "conclusion": "success"},'
    '{"id": 903, "name": "Binaries smoke gate", "status": "completed", "conclusion": "success"}]}',
  );
}

void main() {
  test('probe scripts exist and carry the exec bit', () {
    for (final f in [
      'scripts/publish_claim_probe.sh',
      'scripts/publish_gate.sh',
    ]) {
      expect(File(f).existsSync(), isTrue, reason: f);
      expect(File(f).statSync().modeString()[2], 'x', reason: f);
    }
  });

  group('publish_claim_probe.sh — release-assets channel (AC6)', () {
    test('claimed: every required asset present on the release', () {
      final sha = _fixtureRepo('ra-claimed-repo');
      final stub = _installStubs(
        'ra-claimed',
        Directory('${_root.path}/ra-claimed-repo'),
      );
      File(
        '${stub.stubDir}/assets.txt',
      ).writeAsStringSync('Fa-1.0.9-arm64.dmg\nFa-1.0.9-x64.dmg\n');
      final r = _run('publish_claim_probe.sh', [
        '--channel',
        'release-assets',
        '--tag',
        'v1.0.9',
        '--asset',
        'Fa-1.0.9-arm64.dmg,Fa-1.0.9-x64.dmg',
        '--sha',
        sha,
      ], stub);
      expect(r['exit'], '0');
      expect(r['stdoutLast'], 'claimed');
      expect(r['outClaim'], 'claimed');
    });

    test('unclaimed: release missing an asset / no release at all', () {
      _fixtureRepo('ra-unclaimed-repo');
      final stub = _installStubs(
        'ra-unclaimed',
        Directory('${_root.path}/ra-unclaimed-repo'),
      );
      File(
        '${stub.stubDir}/assets.txt',
      ).writeAsStringSync('Fa-1.0.9-arm64.dmg\n');
      final r = _run('publish_claim_probe.sh', [
        '--channel',
        'release-assets',
        '--tag',
        'v1.0.9',
        '--asset',
        'Fa-1.0.9-arm64.dmg,Fa-1.0.9-x64.dmg',
      ], stub);
      expect(r['stdoutLast'], 'unclaimed');

      final stub2 = _installStubs(
        'ra-none',
        Directory('${_root.path}/ra-unclaimed-repo'),
      );
      File('${stub2.stubDir}/release-not-found').writeAsStringSync('1');
      final r2 = _run('publish_claim_probe.sh', [
        '--channel',
        'release-assets',
        '--tag',
        'v1.0.9',
        '--asset',
        'Fa-1.0.9-arm64.dmg',
      ], stub2);
      expect(r2['stdoutLast'], 'unclaimed');
    });

    test('unknown: API error (not a missing release) ⇒ unknown', () {
      final stub = _installStubs(
        'ra-unknown',
        Directory('${_root.path}/ra-unclaimed-repo'),
      );
      File('${stub.stubDir}/api-fail').writeAsStringSync('1');
      final r = _run('publish_claim_probe.sh', [
        '--channel',
        'release-assets',
        '--tag',
        'v1.0.9',
        '--asset',
        'a.dmg',
      ], stub);
      expect(r['stdoutLast'], 'unknown');
      expect(r['exit'], '0');
    });
  });

  group('publish_claim_probe.sh — workflow-run channel (AC7/AC11)', () {
    final title = 'build-mobile (none/all)';
    final sha = 'abc123def4567890abcdef1234567890abcdef12';

    test('in-flight: matching queued/in_progress run', () {
      final stub = _installStubs('wr-flight', Directory(_root.path));
      _writeRuns(stub, [
        {
          'databaseId': 11,
          'createdAt': _isoAgo(120),
          'displayTitle': title,
          'headSha': sha,
          'status': 'in_progress',
          'conclusion': null,
        },
      ]);
      final r = _run('publish_claim_probe.sh', [
        '--channel',
        'workflow-run',
        '--workflow',
        'build-mobile.yml',
        '--title',
        title,
        '--sha',
        sha,
      ], stub);
      expect(r['stdoutLast'], 'in-flight');
    });

    test('claimed: matching successful run', () {
      final stub = _installStubs('wr-claimed', Directory(_root.path));
      _writeRuns(stub, [
        {
          'databaseId': 12,
          'createdAt': _isoAgo(600),
          'displayTitle': title,
          'headSha': sha,
          'status': 'completed',
          'conclusion': 'success',
        },
      ]);
      final r = _run('publish_claim_probe.sh', [
        '--channel',
        'workflow-run',
        '--workflow',
        'build-mobile.yml',
        '--title',
        title,
        '--sha',
        sha,
      ], stub);
      expect(r['stdoutLast'], 'claimed');
    });

    test(
      'E10/IT-9 intent: killed producer (failed run inside the window) ⇒ intent, never unclaimed',
      () {
        final stub = _installStubs('wr-intent', Directory(_root.path));
        _writeRuns(stub, [
          {
            'databaseId': 13,
            'createdAt': _isoAgo(300),
            'displayTitle': title,
            'headSha': sha,
            'status': 'completed',
            'conclusion': 'failure',
          },
        ]);
        final r = _run('publish_claim_probe.sh', [
          '--channel',
          'workflow-run',
          '--workflow',
          'build-mobile.yml',
          '--title',
          title,
          '--sha',
          sha,
        ], stub);
        expect(r['stdoutLast'], 'intent');
      },
    );

    test(
      'intent expires: failed run beyond INTENT_WINDOW_SECS ⇒ unclaimed',
      () {
        final stub = _installStubs('wr-intent-expired', Directory(_root.path));
        _writeRuns(stub, [
          {
            'databaseId': 14,
            'createdAt': _isoAgo(7 * 3600),
            'displayTitle': title,
            'headSha': sha,
            'status': 'completed',
            'conclusion': 'failure',
          },
        ]);
        final r = _run('publish_claim_probe.sh', [
          '--channel',
          'workflow-run',
          '--workflow',
          'build-mobile.yml',
          '--title',
          title,
          '--sha',
          sha,
        ], stub);
        expect(r['stdoutLast'], 'unclaimed');
      },
    );

    test('title + headSha + self-run-id filters (never finds itself)', () {
      final otherSha = sha.replaceAll('a', 'b');
      final stub = _installStubs('wr-filters', Directory(_root.path));
      _writeRuns(stub, [
        {
          'databaseId': 99,
          'createdAt': _isoAgo(60),
          'displayTitle': title,
          'headSha': sha,
          'status': 'in_progress',
          'conclusion': null,
        },
        {
          'databaseId': 15,
          'createdAt': _isoAgo(60),
          'displayTitle': 'build-mobile (all/none)',
          'headSha': sha,
          'status': 'in_progress',
          'conclusion': null,
        },
        {
          'databaseId': 16,
          'createdAt': _isoAgo(60),
          'displayTitle': title,
          'headSha': otherSha,
          'status': 'in_progress',
          'conclusion': null,
        },
      ]);
      final r = _run('publish_claim_probe.sh', [
        '--channel',
        'workflow-run',
        '--workflow',
        'build-mobile.yml',
        '--title',
        title,
        '--sha',
        sha,
        '--self-run-id',
        '99',
      ], stub);
      // Both remaining candidates are filtered by title/sha ⇒ nothing matches.
      expect(r['stdoutLast'], 'unclaimed');
    });

    test('unknown: API error ⇒ unknown', () {
      final stub = _installStubs('wr-unknown', Directory(_root.path));
      File('${stub.stubDir}/api-fail').writeAsStringSync('1');
      final r = _run('publish_claim_probe.sh', [
        '--channel',
        'workflow-run',
        '--workflow',
        'build-mobile.yml',
      ], stub);
      expect(r['stdoutLast'], 'unknown');
    });

    test('usage: no --channel ⇒ exit 2', () {
      final stub = _installStubs('wr-usage', Directory(_root.path));
      final env = {
        'PATH': '${stub.bin}:${Platform.environment['PATH'] ?? ''}',
        'GH_STUB_DIR': stub.stubDir,
      };
      final r = Process.runSync('bash', [
        'scripts/publish_claim_probe.sh',
      ], environment: env);
      expect(r.exitCode, 2);
    });
  });

  group('publish_gate.sh — composition (AC2/AC8/AC10/E8/E9)', () {
    test(
      'freshness: HEAD != --sha ⇒ skip green with the head-moved notice (AC8/E6)',
      () {
        final sha = _fixtureRepo('pg-moved-repo');
        final repo = Directory('${_root.path}/pg-moved-repo');
        File('${repo.path}/f.txt').writeAsStringSync('two\n');
        _git(['add', '.'], cwd: repo.path);
        _git(['commit', '-q', '-m', 'two'], cwd: repo.path);
        final newSha = Process.runSync(_realGit, [
          'rev-parse',
          'HEAD',
        ], workingDirectory: repo.path).stdout.toString().trim();
        final stub = _installStubs('pg-moved', repo);
        final r = _run(
          'publish_gate.sh',
          ['--channel', 'testflight', '--sha', sha],
          stub,
          cwd: repo.path,
        );
        expect(r['exit'], '0');
        expect(r['outPublish'], 'skip');
        expect(r['stdout'], contains('head moved'));
        expect(newSha, isNot(sha));
      },
    );

    test(
      'proceed path: fresh + green + unclaimed ⇒ publish=proceed, exit 0',
      () {
        final sha = _fixtureRepo('pg-proceed-repo');
        final repo = Directory('${_root.path}/pg-proceed-repo');
        final stub = _installStubs('pg-proceed', repo);
        _writeRuns(stub, []);
        _writeAllSuccess(stub);
        final r = _run(
          'publish_gate.sh',
          [
            '--channel',
            'testflight',
            '--sha',
            sha,
            '--workflow',
            'build-mobile.yml',
            '--title',
            'build-mobile (none/all)',
          ],
          stub,
          cwd: repo.path,
        );
        expect(r['exit'], '0');
        expect(r['outPublish'], 'proceed');
        expect(r['outVerdict'], 'green');
        expect(r['outClaim'], 'unclaimed');
      },
    );

    test('red verdict ⇒ skip (AC2), stubbed gate red', () {
      final sha = _fixtureRepo('pg-red-repo');
      final repo = Directory('${_root.path}/pg-red-repo');
      final stub = _installStubs('pg-red', repo);
      _writeRuns(stub, []);
      File('${stub.stubDir}/check-runs.json').writeAsStringSync(
        '{"total_count": 1, "check_runs": [{"id": 1, "name": "Quality gate", "status": "completed", "conclusion": "failure"}]}',
      );
      final r = _run(
        'publish_gate.sh',
        ['--channel', 'testflight', '--sha', sha],
        stub,
        cwd: repo.path,
      );
      expect(r['outPublish'], 'skip');
      expect(r['outVerdict'], 'red');
      expect(r['exit'], '0');
    });

    test('claimed claim ⇒ skip naming the claim (AC6)', () {
      final sha = _fixtureRepo('pg-claimed-repo');
      final repo = Directory('${_root.path}/pg-claimed-repo');
      final stub = _installStubs('pg-claimed', repo);
      _writeAllSuccess(stub);
      _writeRuns(stub, [
        {
          'databaseId': 21,
          'createdAt': _isoAgo(900),
          'displayTitle': 'build-mobile (none/all)',
          'headSha': sha,
          'status': 'completed',
          'conclusion': 'success',
        },
      ]);
      final r = _run(
        'publish_gate.sh',
        [
          '--channel',
          'testflight',
          '--sha',
          sha,
          '--workflow',
          'build-mobile.yml',
          '--title',
          'build-mobile (none/all)',
        ],
        stub,
        cwd: repo.path,
      );
      expect(r['outPublish'], 'skip');
      expect(r['outClaim'], 'claimed');
      expect(r['stdout'], contains('claimed'));
    });

    test('intent claim ⇒ skip (AC11: orphan cannot double-submit)', () {
      final sha = _fixtureRepo('pg-intent-repo');
      final repo = Directory('${_root.path}/pg-intent-repo');
      final stub = _installStubs('pg-intent', repo);
      _writeAllSuccess(stub);
      _writeRuns(stub, [
        {
          'databaseId': 22,
          'createdAt': _isoAgo(300),
          'displayTitle': 'build-mobile (none/all)',
          'headSha': sha,
          'status': 'completed',
          'conclusion': 'canceled',
        },
      ]);
      final r = _run(
        'publish_gate.sh',
        [
          '--channel',
          'testflight',
          '--sha',
          sha,
          '--workflow',
          'build-mobile.yml',
          '--title',
          'build-mobile (none/all)',
        ],
        stub,
        cwd: repo.path,
      );
      expect(r['outPublish'], 'skip');
      expect(r['outClaim'], 'intent');
    });

    test('E9: --force bypasses the claim probe but NEVER the verdict gate', () {
      final sha = _fixtureRepo('pg-force-repo');
      final repo = Directory('${_root.path}/pg-force-repo');
      final stub = _installStubs('pg-force', repo);
      _writeAllSuccess(stub);
      _writeRuns(stub, [
        {
          'databaseId': 23,
          'createdAt': _isoAgo(300),
          'displayTitle': 'build-mobile (none/all)',
          'headSha': sha,
          'status': 'completed',
          'conclusion': 'success',
        },
      ]);
      final r = _run(
        'publish_gate.sh',
        [
          '--channel',
          'testflight',
          '--sha',
          sha,
          '--force',
          '--workflow',
          'build-mobile.yml',
          '--title',
          'build-mobile (none/all)',
        ],
        stub,
        cwd: repo.path,
      );
      expect(r['outPublish'], 'proceed', reason: 'force skips the claim probe');
      expect(r['outClaim'], 'skipped-by-force');
      final log = File('${stub.stubDir}/gh.log').readAsStringSync();
      expect(
        log.contains('run list'),
        isFalse,
        reason: 'the claim probe never ran',
      );

      // Force does NOT bypass a red verdict.
      final sha2 = _fixtureRepo('pg-force-red-repo');
      final repo2 = Directory('${_root.path}/pg-force-red-repo');
      final stub2 = _installStubs('pg-force-red', repo2);
      File('${stub2.stubDir}/check-runs.json').writeAsStringSync(
        '{"total_count": 1, "check_runs": [{"id": 2, "name": "Quality gate", "status": "completed", "conclusion": "failure"}]}',
      );
      final r2 = _run(
        'publish_gate.sh',
        ['--channel', 'testflight', '--sha', sha2, '--force'],
        stub2,
        cwd: repo2.path,
      );
      expect(r2['outPublish'], 'skip');
      expect(r2['outVerdict'], 'red');
    });

    test('E8: unknown claim + green verdict ⇒ proceed with a warning', () {
      final sha = _fixtureRepo('pg-e8-repo');
      final repo = Directory('${_root.path}/pg-e8-repo');
      final stub = _installStubs('pg-e8', repo);
      _writeAllSuccess(stub);
      // The run-list probe fails while the check-runs read succeeds —
      // unknown claim on a green verdict.
      File('${stub.stubDir}/runlist-fail').writeAsStringSync('1');
      final r = _run(
        'publish_gate.sh',
        [
          '--channel',
          'testflight',
          '--sha',
          sha,
          '--workflow',
          'build-mobile.yml',
          '--title',
          'build-mobile (none/all)',
        ],
        stub,
        cwd: repo.path,
      );
      expect(r['outPublish'], 'proceed');
      expect(r['stdout'], contains('::warning::'));
    });
  });

  group('sha-required (PR review rework: AC2/AC10 — the verdict sha must '
      'be the sha being published)', () {
    test(
      'empty sha + --sha-required ⇒ skip green, NO verdict judged, no probe',
      () {
        // release-appstore dispatches WITHOUT the sha input by default —
        // the gate must never fall back to judging the CHECKOUT (main's
        // tip): an unjudged build must not reach a submit step (R7 class).
        final sha = _fixtureRepo('pg-sr-repo');
        final repo = Directory('${_root.path}/pg-sr-repo');
        final stub = _installStubs('pg-sr', repo);
        // A GREEN checkout verdict is present — the gate must NOT consult
        // it: the failure mode under review was "main's tip is green ⇒
        // proceed" on a build whose own sha was never judged.
        _writeAllSuccess(stub);
        final r = _run(
          'publish_gate.sh',
          ['--channel', 'appstore', '--sha-required'],
          stub,
          cwd: repo.path,
        );
        expect(r['exit'], '0');
        expect(r['outPublish'], 'skip');
        expect(r['outReason'], 'sha-required');
        expect(r['stdout'], contains('::notice::'));
        expect(r['stdout'], contains('sha-required'));
        // No verdict, no claim: nothing was judged.
        final log = File('${stub.stubDir}/gh.log');
        final ghLog = log.existsSync() ? log.readAsStringSync() : '';
        expect(
          ghLog,
          isNot(contains('check-runs')),
          reason:
              'the sha-required skip fires BEFORE any verdict read — '
              'judging the checkout is exactly the bug under review',
        );
        // The fixture checkout's HEAD is `sha` and the verdict gate reads
        // repos/<repo>/commits/<sha>/check-runs — the stub log must not
        // mention that sha at all: no verdict was consulted for the head
        // under judgment, so main's green tip can never proxy for it.
        expect(
          ghLog,
          isNot(contains(sha)),
          reason:
              'no API read for the checkout head ($sha) — the unjudged '
              'build sha must not fall back to the checkout verdict',
        );
      },
    );

    test(
      '--sha-required WITH a sha ⇒ the normal freshness+verdict+claim path',
      () {
        final sha = _fixtureRepo('pg-sr2-repo');
        final repo = Directory('${_root.path}/pg-sr2-repo');
        final stub = _installStubs('pg-sr2', repo);
        _writeAllSuccess(stub);
        final r = _run(
          'publish_gate.sh',
          ['--channel', 'appstore', '--sha-required', '--sha', sha],
          stub,
          cwd: repo.path,
        );
        expect(r['exit'], '0');
        expect(r['outPublish'], 'proceed');
        expect(r['outVerdict'], 'green');
      },
    );

    test('the verdict gate never inherits GITHUB_OUTPUT (no duplicate '
        'verdict=/stray channel= keys in the step summary)', () {
      final sha = _fixtureRepo('pg-go-repo');
      final repo = Directory('${_root.path}/pg-go-repo');
      final stub = _installStubs('pg-go', repo);
      _writeAllSuccess(stub);
      final out = File('${stub.stubDir}/out.txt');
      final r = Process.runSync(
        'bash',
        [
          '${Directory.current.path}/scripts/publish_gate.sh',
          '--channel',
          'appstore',
          '--sha',
          sha,
          '--out',
          out.path,
        ],
        environment: {
          'PATH': '${stub.bin}:${Platform.environment['PATH'] ?? ''}',
          'GH_STUB_DIR': stub.stubDir,
          'GITHUB_REPOSITORY': 'IstiN/flutter_agent_harness',
          'GH_TOKEN': 'fixture-token',
          'FA_REAL_GIT': _realGit,
          'GITHUB_OUTPUT': out.path,
        },
        workingDirectory: repo.path,
      );
      expect(r.exitCode, 0);
      final content = out.readAsStringSync();
      expect(
        'verdict='.allMatches(content),
        hasLength(1),
        reason:
            'the CHILD gate must not append its own verdict= to the '
            'parent step summary (GITHUB_OUTPUT leak)',
      );
      expect(
        content.contains('channel='),
        isFalse,
        reason:
            'the child\'s stray channel= key must not land in the '
            'parent output',
      );
    });
  });
}
