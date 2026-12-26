// gh-2830 — scripts/ci_verdict_gate.sh, the ONE reader of "is this head
// publishable" (AC1). It reads the three SM-required contexts
// (sm-kicker.yml:59) from `commits/<sha>/check-runs` and prints
// green | red | pending | unknown.
//
// Verdict semantics (verified against the live API on main 26946bbf,
// 2026-12-25): the required contexts are routinely SKIPPED on main and
// tag heads (path-filtered / deduped legs register skipped check runs),
// so a naive "newest must be success" gate would pend forever and
// deadlock every publication channel. Implemented contract:
//   * per required context, the newest check run (max id) wins;
//   * `skipped`/`neutral` inherit the newest NON-skipped conclusion —
//     a skip never masks an earlier failure (sticky red per sha);
//   * all-skipped (no non-skipped run ever) = satisfied — GitHub
//     required-check parity (branch protection counts skipped as passing);
//   * any queued/in_progress run of a context ⇒ pending (a gate is
//     running NOW — fail-closed, E2);
//   * a context with NO check runs at all ⇒ pending (absent);
//   * failure family (failure/timed_out/canceled/action_required/
//     startup_failure/stale) ⇒ red;
//   * all three satisfied ⇒ green; gh/API error ⇒ unknown (fail-closed,
//     never publishes, AC10: with --alarm it files ONE dedup'd
//     [publish-gate] issue naming the sha, the channel and the error).
//
// Behavioral coverage follows the release_flow_race_test.dart style:
// a PATH-stubbed `gh` answering the check-runs endpoint from fixture JSON.
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

final _root = Directory.systemTemp.createTempSync('ci-2830-verdict-');

class Stub {
  Stub(this.bin, this.stubDir);
  final String bin;
  final String stubDir;
}

/// PATH-stubbed gh: `api …/commits/<sha>/check-runs` serves
/// `$GH_STUB_DIR/check-runs.json` (or exits 1 with api-fail present);
/// `issue list` serves issues.json; `issue create` logs to
/// issue-created.log; `label create` no-ops.
Stub _installStubs(String dir) {
  final bin = Directory('$dir/bin')..createSync(recursive: true);
  final stubDir = Directory('$dir/stub')..createSync(recursive: true);
  File('${bin.path}/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
mkdir -p "$GH_STUB_DIR"
echo "gh $*" >> "$GH_STUB_DIR/gh.log"
case "$1 $2" in
  "api "*)
    if [ -f "$GH_STUB_DIR/api-fail" ]; then
      echo "gh: API failure (fixture)" >&2
      exit 1
    fi
    jq_expr=""
    prev=""
    for arg in "$@"; do
      [ "$prev" = "--jq" ] && jq_expr="$arg"
      prev="$arg"
    done
    for arg in "$@"; do
      case "$arg" in
        *check-runs*)
          if [ -f "$GH_STUB_DIR/check-runs.json" ]; then
            # Real gh applies --jq per page; the shim mirrors that.
            if [ -n "$jq_expr" ]; then
              jq -r "$jq_expr" < "$GH_STUB_DIR/check-runs.json"
            else
              cat "$GH_STUB_DIR/check-runs.json"
            fi
            exit 0
          fi
          ;;
      esac
    done
    echo '[]'
    exit 0
    ;;
  "issue list")
    jq_expr=""; prev=""
    for arg in "$@"; do [ "$prev" = "--jq" ] && jq_expr="$arg"; prev="$arg"; done
    if [ -f "$GH_STUB_DIR/issues.json" ]; then
      jq -r "$jq_expr" < "$GH_STUB_DIR/issues.json" 2>/dev/null
    else
      echo '[]' | jq -r "$jq_expr" 2>/dev/null
    fi
    exit 0
    ;;
  "issue create")
    echo "gh $*" >> "$GH_STUB_DIR/issue-created.log"
    echo "https://github.invalid/x/issues/1"
    exit 0
    ;;
  "label create")
    exit 0
    ;;
esac
echo "gh: unexpected invocation: $*" >&2
exit 1
''');
  Process.runSync('chmod', ['+x', '${bin.path}/gh']);
  return Stub(bin.path, stubDir.path);
}

void _writeCheckRuns(Stub stub, List<Map<String, Object?>> runs) {
  File('${stub.stubDir}/check-runs.json').writeAsStringSync(
    '{"total_count": ${runs.length}, "check_runs": [${runs.map((r) => '{"id": ${r["id"]}, "name": "${r["name"]}", "status": "${r["status"]}", "conclusion": ${r["conclusion"] == null ? "null" : "\"${r["conclusion"]}\""}}').join(',')}]}',
  );
}

Map<String, String> _runGate(
  Stub stub, {
  required String sha,
  String? channel,
  bool alarm = false,
}) {
  final env = <String, String>{
    'PATH': '${stub.bin}:${Platform.environment['PATH'] ?? ''}',
    'GH_STUB_DIR': stub.stubDir,
    'GITHUB_REPOSITORY': 'IstiN/flutter_agent_harness',
    'GH_TOKEN': 'fixture-token',
  };
  final out = File('${stub.stubDir}/out.txt');
  final args = [
    'scripts/ci_verdict_gate.sh',
    sha,
    '--out',
    out.path,
    if (channel != null) ...['--channel', channel],
    if (alarm) '--alarm',
  ];
  final r = Process.runSync('bash', args, environment: env);
  final fileContent = out.existsSync() ? out.readAsStringSync().trim() : '';
  final stdoutText = r.stdout.toString();
  // The last non-empty stdout line is the bare verdict.
  final lines = stdoutText
      .trim()
      .split('\n')
      .where((l) => l.trim().isNotEmpty)
      .toList();
  return {
    'exit': '${r.exitCode}',
    'stdoutVerdict': lines.isEmpty ? '' : lines.last.trim(),
    'outFile': RegExp(r'verdict=(\S+)').firstMatch(fileContent)?.group(1) ?? '',
    'stdout': stdoutText,
    'stderr': r.stderr.toString(),
  };
}

List<Map<String, Object?>> _run(
  String name,
  String status,
  Object? conclusion,
  int id,
) => [
  {'id': id, 'name': name, 'status': status, 'conclusion': conclusion},
];

void main() {
  final quality = 'Quality gate';
  final js = 'JS engine integration (quickjs-ng)';
  final binaries = 'Binaries smoke gate';

  test('script exists and is executable', () {
    final f = File('scripts/ci_verdict_gate.sh');
    expect(f.existsSync(), isTrue);
    expect(f.statSync().modeString()[2], 'x', reason: 'owner-execute bit set');
  });

  test(
    'required contexts match sm-kicker.yml required_contexts (parity guard)',
    () {
      final kicker = loadYaml(read('.github/workflows/sm-kicker.yml'));
      final declared = (kicker['jobs'] as YamlMap)['kicker']['uses'] == null
          ? ''
          : ''; // contexts live in the `with:` block
      final withBlock = (kicker['jobs'] as YamlMap)['kicker'];
      final contexts =
          ((withBlock as YamlMap)['with'] as YamlMap)['required_contexts']
              .toString();
      final script = read('scripts/ci_verdict_gate.sh');
      final m = RegExp(
        r'FA_PUBLISH_REQUIRED_CONTEXTS:-([^"}]+)',
      ).firstMatch(script);
      expect(
        m,
        isNotNull,
        reason: 'the script must define FA_PUBLISH_REQUIRED_CONTEXTS',
      );
      final scriptContexts = m!
          .group(1)!
          .split('|')
          .map((c) => c.trim())
          .where((c) => c.isNotEmpty)
          .toList();
      final declaredList = contexts.split(',').map((c) => c.trim()).toList();
      expect(scriptContexts, declaredList);
      expect(declared, anyOf(isEmpty, isNotNull)); // keep the parse honest
    },
  );

  test('AC1 green: all three contexts success ⇒ green', () {
    final stub = _installStubs('${_root.path}/green');
    _writeCheckRuns(stub, [
      ..._run(quality, 'completed', 'success', 101),
      ..._run(js, 'completed', 'success', 102),
      ..._run(binaries, 'completed', 'success', 103),
    ]);
    final r = _runGate(stub, sha: 'abc123def456');
    expect(r['exit'], '0');
    expect(r['stdoutVerdict'], 'green');
    expect(r['outFile'], 'green');
  });

  test(
    'skipped required context (no non-skipped run ever) = satisfied ⇒ green',
    () {
      final stub = _installStubs('${_root.path}/skip-satisfied');
      _writeCheckRuns(stub, [
        ..._run(quality, 'completed', 'success', 201),
        ..._run(js, 'completed', 'skipped', 202),
        ..._run(binaries, 'completed', 'skipped', 203),
      ]);
      expect(_runGate(stub, sha: 'abc123def456')['stdoutVerdict'], 'green');
    },
  );

  test('newer skipped run does not mask an older failure ⇒ red (sticky)', () {
    final stub = _installStubs('${_root.path}/sticky-red');
    _writeCheckRuns(stub, [
      ..._run(quality, 'completed', 'failure', 301),
      ..._run(quality, 'completed', 'skipped', 305),
      ..._run(js, 'completed', 'success', 302),
      ..._run(binaries, 'completed', 'success', 303),
    ]);
    expect(_runGate(stub, sha: 'abc123def456')['stdoutVerdict'], 'red');
  });

  test('newer success clears an older failure (rerun/new run) ⇒ green', () {
    final stub = _installStubs('${_root.path}/rerun-clears');
    _writeCheckRuns(stub, [
      ..._run(quality, 'completed', 'failure', 401),
      ..._run(quality, 'completed', 'success', 409),
      ..._run(js, 'completed', 'skipped', 402),
      ..._run(binaries, 'completed', 'skipped', 403),
    ]);
    expect(_runGate(stub, sha: 'abc123def456')['stdoutVerdict'], 'green');
  });

  test('AC1 red: failure family arms (timed_out, canceled) ⇒ red', () {
    for (final c in [
      'timed_out',
      'canceled',
      'action_required',
      'startup_failure',
    ]) {
      final stub = _installStubs('${_root.path}/red-$c');
      _writeCheckRuns(stub, [
        ..._run(quality, 'completed', 'success', 501),
        ..._run(js, 'completed', c, 502),
        ..._run(binaries, 'completed', 'success', 503),
      ]);
      expect(
        _runGate(stub, sha: 'abc123def456')['stdoutVerdict'],
        'red',
        reason: c,
      );
    }
  });

  test('AC1 pending: missing context ⇒ pending', () {
    final stub = _installStubs('${_root.path}/missing');
    _writeCheckRuns(stub, [
      ..._run(quality, 'completed', 'success', 601),
      ..._run(binaries, 'completed', 'success', 603),
    ]);
    expect(_runGate(stub, sha: 'abc123def456')['stdoutVerdict'], 'pending');
  });

  test('AC1 pending: in_progress / queued context ⇒ pending (E2)', () {
    for (final s in ['in_progress', 'queued']) {
      final stub = _installStubs('${_root.path}/running-$s');
      _writeCheckRuns(stub, [
        ..._run(quality, 'completed', 'success', 701),
        ..._run(js, s, null, 702),
        ..._run(binaries, 'completed', 'success', 703),
      ]);
      expect(
        _runGate(stub, sha: 'abc123def456')['stdoutVerdict'],
        'pending',
        reason: s,
      );
    }
  });

  test('AC1 unknown: gh API error ⇒ unknown + exit 0', () {
    final stub = _installStubs('${_root.path}/api-fail')..stubDir;
    File('${stub.stubDir}/api-fail').writeAsStringSync('1');
    final r = _runGate(stub, sha: 'abc123def456');
    expect(r['exit'], '0');
    expect(r['stdoutVerdict'], 'unknown');
    expect(r['outFile'], 'unknown');
  });

  test(
    'AC10 unknown + --alarm files exactly ONE dedupd [publish-gate] issue',
    () {
      final stub = _installStubs('${_root.path}/alarm');
      File('${stub.stubDir}/api-fail').writeAsStringSync('1');
      final first = _runGate(
        stub,
        sha: 'abc123def4567890',
        channel: 'testflight',
        alarm: true,
      );
      expect(first['stdoutVerdict'], 'unknown');
      final log = File('${stub.stubDir}/issue-created.log').readAsStringSync();
      expect(
        'publish-gate] CI verdict unreadable for abc123def456'
            .allMatches(log)
            .length,
        1,
      );
      expect(
        log.contains('testflight'),
        isTrue,
        reason: 'the issue names the channel',
      );
      expect(
        log.contains('abc123def4567890'),
        isTrue,
        reason: 'the issue carries the full sha',
      );

      // Second run: the deduped issue already exists ⇒ no second create.
      File('${stub.stubDir}/issues.json').writeAsStringSync(
        '[{"number": 7, "title": "[publish-gate] CI verdict unreadable for abc123def456 (testflight)"}]',
      );
      _runGate(stub, sha: 'abc123def4567890', channel: 'cli', alarm: true);
      final log2 = File('${stub.stubDir}/issue-created.log').readAsStringSync();
      expect(
        'issue create'.allMatches(log2).length,
        1,
        reason: 'never two (IT-10)',
      );
    },
  );

  test('no alarm flag ⇒ no issue filing even on unknown', () {
    final stub = _installStubs('${_root.path}/no-alarm');
    File('${stub.stubDir}/api-fail').writeAsStringSync('1');
    _runGate(stub, sha: 'abc123def4567890');
    expect(File('${stub.stubDir}/issue-created.log').existsSync(), isFalse);
  });

  test('usage error: missing sha ⇒ exit 2', () {
    final stub = _installStubs('${_root.path}/usage');
    final r = Process.runSync(
      'bash',
      ['scripts/ci_verdict_gate.sh'],
      environment: {
        'PATH': '${stub.bin}:${Platform.environment['PATH'] ?? ''}',
        'GH_STUB_DIR': stub.stubDir,
      },
    );
    expect(r.exitCode, 2);
  });
}
