// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// gh-2872 — UT-CIRED-SCOPE-PARSER-* / UT-CIRED-LEGACY-2866-* /
/// UT-CIRED-FAILOPEN-* / UT-CIRED-NO-SPAM-*: scripts/ci_red_gate.sh, the
/// preflight reader of the release-train circuit breaker.
///
/// Pinned here (shell-harness style, PATH-stubbed `gh`, mirroring
/// ci_2830_train_gate_test.dart):
///   P-1  markers are unioned across the BODY + COMMENTS of every OPEN
///        `ci-red` issue; multiple issues/runs/scopes aggregate;
///   P-2  the query is state=open, label=ci-red only (closed blockers
///        clear the scope — E9's contract lives in the query);
///   P-3  malformed/unknown-scope markers are ignored WITH a warning,
///        never reddening the caller (rc 0 — fail-open);
///   P-4  LEGACY fallback (#2866): an open ci-red issue with NO marker
///        but the current ci-red-report body shape ("**Failed/cancelled
///        jobs:** macOS app set (pre-stage wait) [failure], ...")
///        resolves to exactly `macos` — not linux/windows/publish (AC2);
///   P-5  fail-open on API failure: warning + every scope false + rc 0 —
///        the train attempts builds as today (AC6);
///   P-6  injection-safe: issue text is DATA, never eval'd;
///   P-7  no-spam: the gate READS issues, never writes (no `gh issue
///        create`/`comment` anywhere in the script, none in the gh log);
///   P-8  `--is-blocked SCOPE` mode for child/daily producers: rc 0 =
///        blocked, rc 1 = not blocked (also on fail-open — a broken
///        probe must never block a leg);
///   P-9  outputs carry publish_fail_closed=true when ANY whitelisted
///        scope is blocked (fail-closed publication wiring, AC4).
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

final _root = Directory.systemTemp.createTempSync('ci-2872-gate-');
final _script = '${Directory.current.path}/scripts/ci_red_gate.sh';

const _macosJobsLine =
    '**Failed/cancelled jobs:** macOS app set (pre-stage wait) [failure], macOS app set on the release (gh-2718 gate) [failure]';

String _marker({
  List<String> scopes = const ['macos'],
  int run = 52688137435,
  List<String> jobs = const ['macOS app set (pre-stage wait)'],
}) =>
    '<!-- fa-ci-red-scopes '
    '{"scopes":[${scopes.map((s) => '"$s"').join(',')}],' // ignore: lines_longer_than_80_chars
    '"run":$run,"jobs":[${jobs.map((s) => '"$s"').join(',')}]} -->';

class Gate {
  final String stubDir;
  final String outPath;
  late int exitCode;
  late String output;
  late Map<String, String> outputs;
  late List<String> ghLog;

  Gate(this.stubDir) : outPath = '$stubDir/github_output';

  String operator [](String key) => outputs[key] ?? '';

  bool blocked(String scope) => this['blocked_$scope'] == 'true';
}

Gate _install(
  String name, {
  Map<String, String> env = const {},
  void Function(String stubDir)? seed,
  bool apiFail = false,
  bool isBlockedProbe = false,
  String probeScope = 'macos',
}) {
  final dir = Directory('${_root.path}/$name')..createSync(recursive: true);
  final bin = Directory('${dir.path}/bin')..createSync();
  final stubDir = dir.path;
  File('${bin.path}/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
{ printf 'gh'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "$GH_STUB_DIR/gh.log"
if [ -f "$GH_STUB_DIR/api-fail" ]; then
  echo "gh: API failure (fixture)" >&2
  exit 1
fi
serve() { # $1 fixture file (raw JSON back; gh applies --jq per page in
  #        real life — the script post-filters with its own jq stages)
  if [ -f "$1" ]; then cat "$1"; else echo '[]'; fi
}
case "$1 $2" in
  "issue list"*)
    serve "$GH_STUB_DIR/issues.json"
    exit 0 ;;
  "api "*)
    for arg in "$@"; do
      case "$arg" in
        */comments*)
          n="${arg%/comments*}"; n="${n##*/}"
          serve "$GH_STUB_DIR/comments-$n.json"
          exit 0 ;;
      esac
    done
    echo '[]'; exit 0 ;;
esac
echo "gh: unexpected invocation: $*" >&2
exit 1
''');
  Process.runSync('chmod', ['+x', '${bin.path}/gh']);
  seed?.call(stubDir);
  if (apiFail) File('$stubDir/api-fail').writeAsStringSync('1\n');
  final args = isBlockedProbe
      ? <String>['--is-blocked', probeScope]
      : <String>[];
  final r = Process.runSync(
    'bash',
    [_script, ...args],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
    environment: {
      ...env,
      'PATH': '${bin.path}:${Platform.environment['PATH'] ?? ''}',
      'GH_STUB_DIR': stubDir,
      'GH_TOKEN': 'stub-token',
      'GITHUB_REPOSITORY': 'OWNER/REPO',
      'GITHUB_OUTPUT': '$stubDir/github_output',
    },
  );
  final g = Gate(stubDir);
  g.exitCode = r.exitCode;
  g.output = '${r.stdout}\n${r.stderr}';
  g.outputs = <String, String>{};
  final f = File(g.outPath);
  if (f.existsSync()) {
    for (final line in f.readAsStringSync().split('\n')) {
      final m = RegExp(r'^([a-z_]+)=(.*)$').firstMatch(line);
      if (m != null) g.outputs[m.group(1)!] = m.group(2)!;
    }
  }
  g.ghLog = File('$stubDir/gh.log').existsSync()
      ? File('$stubDir/gh.log').readAsLinesSync()
      : <String>[];
  return g;
}

Issue _issue(int number, String body) => Issue(number, body);

class Issue {
  final int number;
  final String body;
  Issue(this.number, this.body);
  // gh-2893: the gate's author gate is FAIL-CLOSED (is-trusted-author no
  // longer honors the empty/empty fixture shortcut), and the trust
  // surfaces fetch author_association per issue. These fixtures model the
  // ci-red-report writer, so they name the bot author explicitly —
  // `gh issue list --json author` + the per-issue association fetch
  // resolve to a trusted author again.
  String toJson() =>
      '{"number":$number,"body":${_jsonString(body)},'
      '"author":{"login":"github-actions[bot]"}}';
}

String _jsonString(String s) =>
    '"${s.replaceAll(r'\', r'\\').replaceAll('"', r'\"').replaceAll('\n', r'\n')}"';

String _issuesJson(List<Issue> issues) =>
    '[${issues.map((i) => i.toJson()).join(',')}]';

String _commentsJson(List<String> bodies) =>
    // gh-2893: comment trust is fail-closed — name the bot author (these
    // fixtures model the ci-red-report comments) instead of relying on
    // the removed empty/empty fail-open.
    '[${bodies.map((b) => '{"body":${_jsonString(b)},"user":{"login":"github-actions[bot]"},"author_association":"NONE"}').join(',')}]';

void main() {
  setUp(() {
    // injection probe target must not exist when an injection-safety test
    // starts (P-6)
    final pwn = File('/tmp/gh-2872-injection-probe');
    if (pwn.existsSync()) pwn.deleteSync();
  });

  test('script exists with the exec bit', () {
    final f = File(_script);
    expect(f.existsSync(), isTrue, reason: 'scripts/ci_red_gate.sh missing');
    expect(f.statSync().modeString()[2], 'x');
  });

  group('P-1/P-2 — marker parser (body + comments, open issues only)', () {
    test('marker in the body blocks its scope', () {
      final g = _install(
        'body-marker',
        seed: (stubDir) => File(
          '$stubDir/issues.json',
        ).writeAsStringSync(_issuesJson([_issue(286, '${_marker()}\n\nbody')])),
      );
      expect(g.exitCode, 0, reason: g.output);
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g['blocked_scopes'], 'macos');
      expect(g['publish_fail_closed'], 'true');
      expect(g['blockers'], contains('286'));
      expect(g.blocked('linux'), isFalse, reason: g.output);
      expect(g.blocked('windows'), isFalse, reason: g.output);
    });

    test('marker in a COMMENT (clean body) unions too', () {
      final g = _install(
        'comment-marker',
        seed: (stubDir) {
          File(
            '$stubDir/issues.json',
          ).writeAsStringSync(_issuesJson([_issue(286, 'human text only')]));
          File(
            '$stubDir/comments-286.json',
          ).writeAsStringSync(_commentsJson([_marker()]));
        },
      );
      expect(g.exitCode, 0, reason: g.output);
      expect(g.blocked('macos'), isTrue, reason: g.output);
    });

    test('body marker + comment marker UNION (dedupe: a later train comments '
        'on the open issue, so the second platform arrives ONLY as a '
        'comment — review PRRT_kwDOTXdlLc7KtNlL/AC1/E2)', () {
      final g = _install(
        'body-plus-comment-union',
        seed: (stubDir) {
          File('$stubDir/issues.json').writeAsStringSync(
            _issuesJson([
              _issue(286, '${_marker(scopes: ['macos'])}\nbody'),
            ]),
          );
          File('$stubDir/comments-286.json').writeAsStringSync(
            _commentsJson([
              _marker(scopes: ['windows'], run: 2),
            ]),
          );
        },
      );
      expect(g.exitCode, 0, reason: g.output);
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g.blocked('windows'), isTrue, reason: g.output);
      expect(g['blocked_scopes'], 'macos,windows', reason: g.output);
      expect(g['publish_fail_closed'], 'true', reason: g.output);
      expect(g.blocked('linux'), isFalse, reason: g.output);
    });

    test('multiple issues/runs/scopes aggregate', () {
      final g = _install(
        'multi-issue',
        seed: (stubDir) {
          File('$stubDir/issues.json').writeAsStringSync(
            _issuesJson([
              _issue(286, '${_marker(scopes: ['macos'])}\nbody'),
              _issue(290, '${_marker(scopes: ['windows'], run: 42)}\nbody'),
              _issue(291, '${_marker(scopes: ['linux'], run: 43)}\nbody'),
            ]),
          );
        },
      );
      expect(g.exitCode, 0, reason: g.output);
      for (final s in ['macos', 'windows', 'linux']) {
        expect(g.blocked(s), isTrue, reason: 'scope $s: ${g.output}');
      }
      expect(g.blocked('web'), isFalse);
      expect(g['blocked_scopes'], 'linux,macos,windows');
      expect(g['blockers'], contains('286'));
      expect(g['blockers'], contains('290'));
      expect(g['blockers'], contains('291'));
    });

    test('the query is state=open + label=ci-red only (P-2)', () {
      final g = _install(
        'query-shape',
        seed: (stubDir) =>
            File('$stubDir/issues.json').writeAsStringSync(_issuesJson([])),
      );
      final listCall = g.ghLog.firstWhere((l) => l.contains('issue list'));
      expect(listCall, contains('--state open'));
      expect(listCall, contains('--label ci-red'));
    });
  });

  group('P-3 — malformed / unknown-scope markers', () {
    test('malformed marker warns and is ignored, others still apply', () {
      final g = _install(
        'malformed',
        seed: (stubDir) {
          File('$stubDir/issues.json').writeAsStringSync(
            _issuesJson([
              _issue(300, '<!-- fa-ci-red-scopes {"scopes": [not json -->'),
              _issue(301, _marker(scopes: ['linux'], run: 7)),
            ]),
          );
        },
      );
      expect(g.exitCode, 0, reason: g.output);
      expect(g.output, contains('warning'));
      expect(g.blocked('linux'), isTrue, reason: g.output);
      expect(g.blocked('macos'), isFalse, reason: g.output);
    });

    test('unknown scopes inside a marker are dropped with a warning', () {
      final g = _install(
        'unknown-scope',
        seed: (stubDir) => File('$stubDir/issues.json').writeAsStringSync(
          _issuesJson([
            _issue(302, _marker(scopes: ['deploy-keys', 'macos'], run: 8)),
          ]),
        ),
      );
      expect(g.exitCode, 0, reason: g.output);
      expect(g.output, contains('deploy-keys'));
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(
        g.blocked('deploy-keys') || g['blocked_scopes'].contains('deploy'),
        isFalse,
      );
    });
  });

  group('P-4 — legacy fallback (#2866, no marker)', () {
    test('the real #2866 body shape resolves to exactly macos (AC2)', () {
      final g = _install(
        'legacy-2866',
        seed: (stubDir) => File('$stubDir/issues.json').writeAsStringSync(
          _issuesJson([
            _issue(
              286,
              '$_macosJobsLine\n'
              '**Run:** https://github.com/OWNER/REPO/actions/runs/123\n'
              '\n'
              'Auto-filed by the ci-red-report leg; assignee ai-teammate. '
              'Closes manually when the ref goes green.',
            ),
          ]),
        ),
      );
      expect(g.exitCode, 0, reason: g.output);
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g.blocked('linux'), isFalse, reason: g.output);
      expect(g.blocked('windows'), isFalse, reason: g.output);
      // E1: no false publish-only misread of the gate symptom name.
      expect(g.blocked('publish'), isFalse, reason: g.output);
      expect(g['publish_fail_closed'], 'true');
    });

    test('legacy fallback + marker union on the same issue', () {
      final g = _install(
        'legacy-plus-marker',
        seed: (stubDir) => File('$stubDir/issues.json').writeAsStringSync(
          _issuesJson([
            _issue(
              286,
              '$_macosJobsLine\n${_marker(scopes: ['windows'], run: 9)}',
            ),
          ]),
        ),
      );
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g.blocked('windows'), isTrue, reason: g.output);
      expect(g.blocked('linux'), isFalse, reason: g.output);
    });

    test('unclassifiable legacy bodies block nothing (fail-open)', () {
      final g = _install(
        'legacy-unknown',
        seed: (stubDir) => File('$stubDir/issues.json').writeAsStringSync(
          _issuesJson([
            _issue(
              303,
              '**Failed/cancelled jobs:** Integration (SDK + PTY smoke) [failure]',
            ),
          ]),
        ),
      );
      expect(g.exitCode, 0, reason: g.output);
      expect(g['blocked'], 'false', reason: g.output);
      expect(g['publish_fail_closed'], 'false', reason: g.output);
      expect(g['blocked_scopes'], isEmpty, reason: g.output);
    });
  });

  group('P-5 — fail-open (AC6)', () {
    test('API failure: warning, every scope false, rc 0', () {
      final g = _install('api-fail', apiFail: true);
      expect(g.exitCode, 0, reason: g.output);
      expect(g.output, contains('warning'));
      expect(g['blocked'], 'false', reason: g.output);
      for (final s in [
        'macos',
        'windows',
        'linux',
        'web',
        'extension',
        'provenance',
        'publish',
        'quality-gate',
      ]) {
        expect(g.blocked(s), isFalse, reason: 'scope $s must fail open');
      }
      // output keys are underscore-normalized for needs.*.outputs wiring
      expect(g.outputs, contains('blocked_quality_gate'));
      expect(g['publish_fail_closed'], 'false');
    });
  });

  group('P-6 — injection safety', () {
    test('issue text is never eval\'d', () {
      final g = _install(
        'injection',
        seed: (stubDir) => File('$stubDir/issues.json').writeAsStringSync(
          _issuesJson([
            _issue(
              304,
              '**Failed/cancelled jobs:** foo; touch /tmp/gh-2872-injection-probe; x [failure]\n'
              '${_marker(scopes: ['macos'], jobs: ['\$(touch /tmp/gh-2872-injection-probe)'])}',
            ),
          ]),
        ),
      );
      expect(g.exitCode, 0, reason: g.output);
      expect(
        File('/tmp/gh-2872-injection-probe').existsSync(),
        isFalse,
        reason: 'issue text must never be executed (P-6)',
      );
    });
  });

  group('P-7 — no tracker writes from the gate', () {
    test('the script never creates or comments on issues', () {
      final src = File(_script).readAsStringSync();
      expect(src.contains('gh issue create'), isFalse);
      expect(src.contains('gh issue comment'), isFalse);
      expect(src.contains('issues/create'), isFalse);
      expect(src.contains('POST'), isFalse, reason: 'read-only gate');
    });

    test('the run only reads', () {
      final g = _install(
        'read-only',
        seed: (stubDir) => File(
          '$stubDir/issues.json',
        ).writeAsStringSync(_issuesJson([_issue(286, _marker())])),
      );
      for (final call in g.ghLog) {
        expect(
          call.contains('issue create') || call.contains('issue comment'),
          isFalse,
          reason: 'gate must not write: $call',
        );
      }
    });
  });

  group('P-8 — --is-blocked probe mode (child/daily producers)', () {
    test('blocked scope exits 0', () {
      final g = _install(
        'probe-blocked',
        isBlockedProbe: true,
        seed: (stubDir) => File(
          '$stubDir/issues.json',
        ).writeAsStringSync(_issuesJson([_issue(286, _marker())])),
      );
      expect(g.exitCode, 0, reason: g.output);
    });

    test('unblocked scope exits 1', () {
      final g = _install(
        'probe-unblocked',
        isBlockedProbe: true,
        probeScope: 'linux',
        seed: (stubDir) => File(
          '$stubDir/issues.json',
        ).writeAsStringSync(_issuesJson([_issue(286, _marker())])),
      );
      expect(g.exitCode, 1, reason: g.output);
    });

    test('fail-open probe exits 1 (never blocks a leg)', () {
      final g = _install('probe-failopen', isBlockedProbe: true, apiFail: true);
      expect(g.exitCode, 1, reason: g.output);
    });
  });

  group('P-9 — summary + output shape', () {
    test('per-scope booleans exist for the whole whitelist', () {
      final g = _install(
        'output-shape',
        seed: (stubDir) =>
            File('$stubDir/issues.json').writeAsStringSync(_issuesJson([])),
      );
      expect(g.exitCode, 0, reason: g.output);
      for (final s in [
        'macos',
        'windows',
        'linux',
        'web',
        'extension',
        'provenance',
        'publish',
        'quality-gate',
      ]) {
        expect(
          g.outputs,
          contains('blocked_${s.replaceAll('-', '_')}'),
          reason: 'output blocked_$s must always exist (wiring reads it)',
        );
      }
    });

    test('blocked run writes a human summary naming issue + scope (AC8)', () {
      final summaryPath = '${_root.path}/summary-macos.md';
      final g = _install(
        'summary',
        env: {'GITHUB_STEP_SUMMARY': summaryPath},
        seed: (stubDir) => File(
          '$stubDir/issues.json',
        ).writeAsStringSync(_issuesJson([_issue(286, _marker())])),
      );
      expect(g.exitCode, 0, reason: g.output);
      final summary = File(summaryPath).readAsStringSync();
      expect(summary, contains('macos'));
      expect(summary, contains('#286'));
      expect(summary, contains('fail-closed'));
    });

    test('unblocked run stays quiet in the summary', () {
      final summaryPath = '${_root.path}/summary-clean.md';
      final g = _install(
        'summary-clean',
        env: {'GITHUB_STEP_SUMMARY': summaryPath},
        seed: (stubDir) =>
            File('$stubDir/issues.json').writeAsStringSync(_issuesJson([])),
      );
      expect(g.exitCode, 0, reason: g.output);
      expect(
        File(summaryPath).existsSync(),
        isFalse,
        reason: 'no blockers ⇒ no summary noise',
      );
    });
  });
}
