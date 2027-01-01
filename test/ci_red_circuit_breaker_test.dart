// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-2893 — the ci-red circuit breaker's GREEN-RECOVERY half
/// (`scripts/ci_red_reconcile.sh` + the `mode:"replace"` marker fold +
/// the infra-or-queue classifier), hermetic PATH-stubbed `gh` fixtures in
/// the ci_2872 shell-harness style.
///
/// RED predictions (recorded BEFORE any production change):
///   - `ci_red_scopes.sh marker ... replace` and the `active-scopes` /
///     `classify-failures` / `green-scopes` subcommands do not exist yet ⇒
///     the dispatcher exits 64 (usage) — predicted first failure for
///     UT-M*/UT-GS*/UT-4*.
///   - `scripts/ci_red_gate.sh` folds every marker as a UNION and honors
///     untrusted comment authors ⇒ UT-G1..G5 fail on the wrong blocked_*
///     outputs (site: `issue_scopes()` + `payload_scopes()`).
///   - `scripts/ci_red_reconcile.sh` does not exist ⇒ every UT-1..UT-5 /
///     UT-E*/IT-* run fails with exit 127 "no such file" (the bootstrap
///     compile/reference error naming the missing production symbol).
///
/// Pinned here:
///   UT-M*  marker writer `replace` mode + the replace-aware
///          `active-scopes` fold (union default, replace snapshot,
///          untrusted entries skipped entirely);
///   UT-G1  gate narrowing: trusted `mode:"replace"` marker supersedes the
///          accumulated union (AC3's reader half);
///   UT-G2  author-gated security: an untrusted NONE/CONTRIBUTOR comment
///          carrying `mode:"replace","scopes":[]` is IGNORED —
///          blocked_macos stays true (AC5);
///   UT-G3  untrusted markers can never ADD a block either;
///   UT-G4  the legacy body fallback is suppressed once a trusted replace
///          marker exists (narrowed-to-empty ⇒ nothing blocks);
///   UT-GS* `green-scopes`: ≥1 classified job per scope AND all its jobs
///          `success` — `skipped` NEVER proves green (AC1's engine);
///   UT-4*  `classify-failures`: pre-stage-wait / gh-2718 completeness
///          gate / ci-sign provisioning / cancelled-with-0-failed-steps
///          ⇒ infra-or-queue; any deterministic red row ⇒ code-defect
///          (AC4);
///   UT-1   skipped train leaves the blocker OPEN (AC1);
///   UT-2   real green execution auto-CLOSES the issue (AC2);
///   UT-3   partial recovery narrows via a trusted replace marker (AC3);
///   UT-5   untrusted spoofed markers never unblock reconcile (AC5);
///   UT-E1  out-of-order runs: green run STARTED before the last red
///          marker never clears (strict run_started_at compare);
///   UT-E2  human-held issues (`pinned` / `needs-human` / untrusted
///          author) are never auto-closed;
///   UT-E3  GitHub API failure ⇒ warn + exit 0, no writes (best-effort);
///   IT-1..3 the full replay: gate blocks → skipped train keeps the
///          blocker → green run closes it → gate unblocked (IT-1/IT-2)
///          and the multi-scope narrow replay (IT-3).
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

final _root = Directory.systemTemp.createTempSync('ci-2893-');
final _scopesSh = '${Directory.current.path}/scripts/ci_red_scopes.sh';
final _gateSh = '${Directory.current.path}/scripts/ci_red_gate.sh';
final _reconcileSh = '${Directory.current.path}/scripts/ci_red_reconcile.sh';

const _tRed = '2026-12-30T10:00:00Z';
const _tGreen = '2026-12-31T08:00:00Z';

String _marker(
  List<String> scopes, {
  int run = 52807455179,
  List<String> jobs = const ['macOS app set (pre-stage wait)'],
  bool replace = false,
}) {
  final payload = replace
      ? '{"v":2,"mode":"replace","scopes":${_jsonArr(scopes)},"run":$run,'
            '"jobs":${_jsonArr(jobs)}}'
      : '{"scopes":${_jsonArr(scopes)},"run":$run,"jobs":${_jsonArr(jobs)}}';
  return '<!-- fa-ci-red-scopes $payload -->';
}

String _jsonArr(List<String> xs) => '[${xs.map((s) => '"$s"').join(',')}]';

String _jsonString(String s) =>
    '"${s.replaceAll(r'\', r'\\').replaceAll('"', r'\"').replaceAll('\n', r'\n')}"';

class Issue {
  final int number;
  final String body;
  final String authorLogin;
  final String createdAt;
  final List<String> labels;
  Issue(
    this.number, {
    this.body = '',
    this.authorLogin = 'github-actions[bot]',
    this.createdAt = _tRed,
    this.labels = const ['ci-red'],
  });

  String toJson() =>
      '{"number":$number,"body":${_jsonString(body)},'
      '"author":{"login":"$authorLogin"},"createdAt":"$createdAt",'
      '"labels":[${labels.map(_labelJson).join(',')}]}';
}

String _labelJson(String l) => '{"name":"$l"}';

class Comment {
  final String body;
  final String authorLogin;
  final String authorAssociation;
  final String createdAt;
  Comment(
    this.body, {
    this.authorLogin = 'github-actions[bot]',
    this.authorAssociation = 'NONE',
    this.createdAt = _tRed,
  });

  String toJson() =>
      '{"body":${_jsonString(body)},'
      '"user":{"login":"$authorLogin"},'
      '"author_association":"$authorAssociation",'
      '"created_at":"$createdAt"}';
}

class Job {
  final String name;
  final String labels;
  final String conclusion;
  final int failedSteps;
  Job(
    this.name, {
    this.labels = '',
    this.conclusion = 'success',
    this.failedSteps = 0,
  });

  String toJson() =>
      '{"name":${_jsonString(name)},'
      '"labels":[${labels.split(',').where((l) => l.isNotEmpty).map((l) => '"$l"').join(',')}],'
      '"conclusion":"$conclusion",'
      '"steps":[${List.generate(failedSteps, (_) => '{"conclusion":"failure"}').join(',')}${failedSteps > 0 ? ',' : ''}{"conclusion":"success"}]}';
}

/// One stubbed `gh` environment shared by the gate and the reconciler
/// harnesses. Fixture files live in [stubDir]:
///   issues.json     — `gh issue list` payload (array of issue objects)
///   comments-N.json — `gh api .../issues/N/comments` payload
///   issue-N.json    — `gh api .../issues/N` payload (author_association)
///   run.json        — `gh api .../actions/runs/<RUN_ID>` payload
///   jobs.json       — `gh api .../actions/runs/<RUN_ID>/jobs` payload
class StubGh {
  final String stubDir;
  StubGh(this.stubDir);

  void seedIssues(List<Issue> issues) => File(
    '$stubDir/issues.json',
  ).writeAsStringSync('[${issues.map((i) => i.toJson()).join(',')}]');

  void seedComments(int number, List<Comment> comments) => File(
    '$stubDir/comments-$number.json',
  ).writeAsStringSync('[${comments.map((c) => c.toJson()).join(',')}]');

  void seedIssueAuthor(int number, String login, String association) =>
      File('$stubDir/issue-$number.json').writeAsStringSync(
        '{"number":$number,"user":{"login":"$login"},'
        '"author_association":"$association"}',
      );

  void seedRun({
    String startedAt = _tGreen,
    String url = 'https://github.com/OWNER/REPO/actions/runs/52999999999',
  }) => File('$stubDir/run.json').writeAsStringSync(
    '{"run_started_at":"$startedAt","html_url":"$url","id":52999999999}',
  );

  void seedJobs(List<Job> jobs) => File(
    '$stubDir/jobs.json',
  ).writeAsStringSync('{"jobs":[${jobs.map((j) => j.toJson()).join(',')}]}');

  void seedApiFail() => File('$stubDir/api-fail').writeAsStringSync('1');

  List<String> get log => File('$stubDir/gh.log').existsSync()
      ? File('$stubDir/gh.log').readAsLinesSync()
      : <String>[];

  bool get closedAnyIssue => log.any((l) => l.contains(' issue close '));
  bool get commentedAnyIssue =>
      log.any((l) => l.contains(' issue comment ')) ||
      log.any((l) => l.contains('BODY-FILE-START'));

  List<String> get bodyFiles {
    final out = <String>[];
    var capture = false;
    for (final line in log) {
      if (line == 'BODY-FILE-START') {
        capture = true;
        continue;
      }
      if (line == 'BODY-FILE-END') {
        capture = false;
        continue;
      }
      if (capture) out.add(line);
    }
    return out;
  }
}

StubGh _install(String name) {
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
serve() { if [ -f "$1" ]; then cat "$1"; else echo '[]'; fi; }
prev=""
for a in "$@"; do
  if [ "$prev" = "--body-file" ] && [ -f "$a" ]; then
    printf 'BODY-FILE-START\n' >> "$GH_STUB_DIR/gh.log"
    cat "$a" >> "$GH_STUB_DIR/gh.log"
    printf '\nBODY-FILE-END\n' >> "$GH_STUB_DIR/gh.log"
  fi
  prev="$a"
done
prev=""
for a in "$@"; do
  if [ "$prev" = "--body-file" ]; then
    if [ -f "$a" ]; then exit 0; fi
  fi
  prev="$a"
done
case "$1 $2" in
  "issue list"*) serve "$GH_STUB_DIR/issues.json"; exit 0 ;;
  "issue close"*) exit 0 ;;
  "issue comment"*) exit 0 ;;
esac
case "$1" in
  api)
    for arg in "$@"; do
      case "$arg" in
        *"/actions/runs/"*"/jobs"*) serve "$GH_STUB_DIR/jobs.json"; exit 0 ;;
        *"/actions/runs/"*) serve "$GH_STUB_DIR/run.json"; exit 0 ;;
        *"/comments") 
          n="${arg%/comments}"; n="${n##*/}"
          serve "$GH_STUB_DIR/comments-$n.json"
          exit 0 ;;
        *"issues/"*)
          n="${arg##*/}"
          case "$n" in
            ''|*[!0-9]*)
              echo "gh: unexpected api invocation: $*" >&2; exit 1 ;;
          esac
          serve "$GH_STUB_DIR/issue-$n.json"
          exit 0 ;;
      esac
    done
    echo '[]'; exit 0 ;;
esac
echo "gh: unexpected invocation: $*" >&2
exit 1
''');
  Process.runSync('chmod', ['+x', '${bin.path}/gh']);
  return StubGh(stubDir);
}

Map<String, String> _runScript(StubGh stub, String script, List<String> args) {
  final outPath = '${stub.stubDir}/github_output';
  final r = Process.runSync(
    'bash',
    [script, ...args],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
    environment: {
      'PATH': '${stub.stubDir}/bin:${Platform.environment['PATH'] ?? ''}',
      'GH_STUB_DIR': stub.stubDir,
      'GH_TOKEN': 'stub-token',
      'GITHUB_REPOSITORY': 'OWNER/REPO',
      'GITHUB_OUTPUT': outPath,
      'RUN_ID': '52999999999',
    },
  );
  return {'exitCode': '${r.exitCode}', 'stdout': r.stdout, 'stderr': r.stderr};
}

/// The gate harness: runs scripts/ci_red_gate.sh against the stub and
/// parses its GITHUB_OUTPUT lines.
class Gate {
  final StubGh stub;
  late final int exitCode;
  late final String output;
  final outputs = <String, String>{};

  Gate._(this.stub, Map<String, String> r) {
    exitCode = int.parse(r['exitCode']!);
    output = '${r['stdout']}\n${r['stderr']}';
    final f = File('${stub.stubDir}/github_output');
    if (f.existsSync()) {
      for (final line in f.readAsStringSync().split('\n')) {
        final m = RegExp(r'^([a-z_]+)=(.*)$').firstMatch(line);
        if (m != null) outputs[m.group(1)!] = m.group(2)!;
      }
    }
  }

  factory Gate.run(StubGh stub) {
    final r = _runScript(stub, _gateSh, <String>[]);
    return Gate._(stub, r);
  }

  String operator [](String key) => outputs[key] ?? '';
  bool blocked(String scope) => this['blocked_$scope'] == 'true';
}

class Reconcile {
  late final int exitCode;
  late final String stdoutText;
  late final String stderrText;
  Reconcile._(Map<String, String> r)
    : exitCode = int.parse(r['exitCode']!),
      stdoutText = r['stdout'] ?? '',
      stderrText = r['stderr'] ?? '';

  factory Reconcile.run(StubGh stub, {bool dryRun = false}) {
    final args = dryRun ? <String>['--dry-run'] : <String>[];
    return Reconcile._(_runScript(stub, _reconcileSh, args));
  }
}

void main() {
  setUpAll(() {});

  tearDownAll(() {
    _root.deleteSync(recursive: true);
  });

  group('UT-M — marker writer replace mode (T1)', () {
    test('UT-M1: marker with replace mode carries v:2 + mode:"replace"', () {
      final r = Process.runSync('bash', [
        _scopesSh,
        'marker',
        '["macos"]',
        '42',
        '["job"]',
        'replace',
      ]);
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, contains('"mode":"replace"'));
      expect(r.stdout, contains('"v":2'));
      expect(r.stdout, contains('"scopes":["macos"]'));
    });

    test('UT-M2: default marker stays union-shaped (no mode field)', () {
      final r = Process.runSync('bash', [
        _scopesSh,
        'marker',
        '["macos"]',
        '42',
        '["job"]',
      ]);
      expect(r.exitCode, 0, reason: r.stderr);
      expect(r.stdout, contains('"scopes":["macos"]'));
      expect(r.stdout, isNot(contains('mode')));
    });

    test('UT-M3: active-scopes folds union default + replace snapshot + '
        're-union, skips malformed and untrusted entries', () async {
      String fold(String entriesJson) {
        final r = Process.runSync(
          'bash',
          [_scopesSh, 'active-scopes', entriesJson],
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
        expect(r.exitCode, 0, reason: r.stderr);
        return r.stdout;
      }

      // union, replace to [macos], then union re-widens to [macos,linux]
      final out = fold(
        '[{"p":${_jsonString('{"scopes":["macos","windows"],"run":1}')},'
        '"at":"$_tRed","trusted":true},'
        '{"p":${_jsonString('{"v":2,"mode":"replace","scopes":["macos"],"run":2}')},'
        '"at":"2026-12-31T08:00:00Z","trusted":true},'
        '{"p":${_jsonString('{"scopes":["linux"],"run":3}')},'
        '"at":"2027-01-02T08:00:00Z","trusted":true}]',
      );
      final parsed = jsonDecode(out) as Map<String, dynamic>;
      // canonical sorted order (jq unique sorts)
      expect(parsed['scopes'], ['linux', 'macos'], reason: out);
      expect(parsed['has_replace'], true, reason: out);
      expect(parsed['last_at'], '2027-01-02T08:00:00Z', reason: out);

      // malformed payload skipped; untrusted replace ignored ENTIRELY
      final out2 = fold(
        '[{"p":${_jsonString('{broken')},'
        '"at":"$_tRed","trusted":true},'
        '{"p":${_jsonString('{"v":2,"mode":"replace","scopes":[],"run":9}')},'
        '"at":"2027-01-01T00:00:00Z","trusted":false},'
        '{"p":${_jsonString('{"scopes":["macos"],"run":4}')},'
        '"at":"$_tRed","trusted":true}]',
      );
      final parsed2 = jsonDecode(out2) as Map<String, dynamic>;
      expect(parsed2['scopes'], ['macos'], reason: out2);
      expect(parsed2['has_replace'], false, reason: out2);
      expect(parsed2['last_at'], _tRed, reason: out2);
    });
  });

  group('UT-T — is-trusted-author is FAIL-CLOSED (gh-2893 review 💡)', () {
    // CWE-287 hardening: the trust control defaults to "honored" no more.
    // A payload with BOTH author fields absent is skipped; fixtures pass
    // trust explicitly via the active-scopes per-entry `trusted` flag.
    int trust(String login, String assoc) => Process.runSync(
      'bash',
      [_scopesSh, 'is-trusted-author', login, assoc],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).exitCode;

    test('empty login + empty association is UNTRUSTED (was fail-open)', () {
      expect(trust('', ''), isNot(0), reason: 'empty/empty must not pass');
    });

    test('a non-bot login with a missing association is UNTRUSTED', () {
      expect(trust('istiN', ''), isNot(0));
      expect(trust('istiN', 'NONE'), isNot(0));
      expect(trust('', 'NONE'), isNot(0));
    });

    test('the machine writers + OWNER/MEMBER stay trusted', () {
      expect(trust('github-actions[bot]', 'NONE'), 0);
      expect(trust('dmtools-factory-bot[bot]', ''), 0);
      expect(trust('istiN', 'OWNER'), 0);
      expect(trust('somehuman', 'MEMBER'), 0);
    });
  });

  group('UT-G — gate replace-aware fold + author trust (T1)', () {
    test('UT-G1 (AC3 reader half): trusted replace marker narrows the '
        'accumulated union', () {
      final stub = _install('gate-narrow')
        ..seedIssues([
          Issue(101, body: '${_marker(['macos', 'windows'])}\nbody'),
        ])
        ..seedComments(101, [
          Comment(
            _marker(['macos'], run: 2, replace: true),
            createdAt: _tGreen,
          ),
        ]);
      final g = Gate.run(stub);
      expect(g.exitCode, 0, reason: g.output);
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g.blocked('windows'), isFalse, reason: g.output);
      expect(g['blocked_scopes'], 'macos', reason: g.output);
      expect(g['publish_fail_closed'], 'true', reason: g.output);
    });

    test('UT-G2 (AC5): untrusted NONE-author replace-to-empty comment is '
        'ignored — blocked_macos stays true', () {
      final stub = _install('gate-spoof-replace')
        ..seedIssues([
          Issue(102, body: '${_marker(['macos'])}\nbody'),
        ])
        ..seedComments(102, [
          Comment(
            _marker(<String>[], run: 9, replace: true),
            authorLogin: 'spoofy-mcspoofface',
            authorAssociation: 'NONE',
            createdAt: _tGreen,
          ),
        ]);
      final g = Gate.run(stub);
      expect(g.exitCode, 0, reason: g.output);
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g['blocked'], 'true', reason: g.output);
    });

    test('UT-G3 (AC5): an untrusted marker can never ADD a block either', () {
      final stub = _install('gate-spoof-add')
        ..seedIssues([Issue(103, body: 'plain human text')])
        ..seedComments(103, [
          Comment(
            _marker(['linux'], run: 9),
            authorLogin: 'random-contributor',
            authorAssociation: 'CONTRIBUTOR',
          ),
        ]);
      final g = Gate.run(stub);
      expect(g.exitCode, 0, reason: g.output);
      expect(g.blocked('linux'), isFalse, reason: g.output);
      expect(g['blocked'], 'false', reason: g.output);
    });

    test('UT-G4: trusted OWNER-author markers are honored; the legacy body '
        'fallback is suppressed once a trusted replace narrows to empty', () {
      final stub = _install('gate-owner-narrow-empty')
        ..seedIssues([
          Issue(
            104,
            authorLogin: 'owndrv',
            body:
                '**Failed/cancelled jobs:** macOS app set (pre-stage wait) [failure]\n'
                '${_marker(['macos'])}',
          ),
        ])
        ..seedIssueAuthor(104, 'owndrv', 'OWNER')
        ..seedComments(104, [
          Comment(
            _marker(<String>[], run: 12, replace: true),
            authorLogin: 'owndrv',
            authorAssociation: 'OWNER',
            createdAt: _tGreen,
          ),
        ]);
      final g = Gate.run(stub);
      expect(g.exitCode, 0, reason: g.output);
      expect(g.blocked('macos'), isFalse, reason: g.output);
      expect(g['blocked'], 'false', reason: g.output);
    });

    test('UT-G5 (back-compat): legacy fallback still blocks marker-less '
        'issues (gh-2872 P-4 pin, moved forward)', () {
      final stub = _install('gate-legacy')
        ..seedIssues([
          Issue(
            286,
            authorLogin: 'github-actions[bot]',
            body:
                '**Failed/cancelled jobs:** macOS app set (pre-stage wait) [failure]',
          ),
        ]);
      final g = Gate.run(stub);
      expect(g.exitCode, 0, reason: g.output);
      expect(g.blocked('macos'), isTrue, reason: g.output);
    });

    test('UT-G6 (gh-2893 review ⚠️): a trusted OWNER-authored issue BODY '
        'marker blocks — the gate fetches author_association per issue, '
        'it does not pass an empty one', () {
      // Before the fix the gate called `is-trusted-author "$login" ''`:
      // a non-bot OWNER login with an empty association is untrusted,
      // so the body marker in this fixture was silently dropped and
      // blocked_macos came out false (predicting exactly that RED).
      // The reconciler honors the same marker — the trust surfaces
      // must agree (docs/ci.md: "body + comment ... AUTHOR-GATED").
      final stub = _install('gate-owner-body-marker')
        ..seedIssues([
          Issue(
            108,
            authorLogin: 'owndrv',
            body: '${_marker(['macos'])}\nowner-written blocker body',
          ),
        ])
        ..seedIssueAuthor(108, 'owndrv', 'OWNER');
      final g = Gate.run(stub);
      expect(g.exitCode, 0, reason: g.output);
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g['blocked_scopes'], 'macos', reason: g.output);
    });
  });

  group('UT-GS — green-scopes derivation (T4)', () {
    test('UT-GS1: scope green iff ≥1 classified job and ALL its jobs '
        'succeeded; skipped never green; unknown names ignored', () {
      final r = Process.runSync('bash', [
        _scopesSh,
        'green-scopes',
        _jobsJson([
          Job('Build macOS arm64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS x86_64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS CLI', labels: 'self-hosted,macos-m5'),
          Job('Build Windows installer'),
          Job('Quality gate'),
          Job('ci-red blocked-scope gate (gh-2872)'),
        ]),
      ]);
      expect(r.exitCode, 0, reason: r.stderr);
      expect(jsonDecode(r.stdout), [
        'macos',
        'quality-gate',
        'windows',
      ], reason: r.stdout);
    });

    test('UT-GS3: a still-RUNNING sibling job is neutral — the dispatch '
        'flow proves the scope from its concluded build jobs', () {
      final r = Process.runSync('bash', [
        _scopesSh,
        'green-scopes',
        _jobsJson([
          Job('Build macOS arm64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS x86_64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS CLI', labels: 'self-hosted,macos-m5'),
          Job('Release macOS', conclusion: ''), // still running
        ]),
      ]);
      expect(r.exitCode, 0, reason: r.stderr);
      expect(jsonDecode(r.stdout), ['macos'], reason: r.stdout);
    });

    test('UT-GS4: pending-only scope proves nothing; a failed concluded '
        'job disqualifies like a skipped one', () {
      final pendingOnly = Process.runSync('bash', [
        _scopesSh,
        'green-scopes',
        _jobsJson([Job('Release macOS', conclusion: '')]),
      ]);
      expect(jsonDecode(pendingOnly.stdout), <String>[]);

      final failed = Process.runSync('bash', [
        _scopesSh,
        'green-scopes',
        _jobsJson([
          Job('Build macOS arm64', labels: 'self-hosted,macos-m5'),
          Job('Release macOS', conclusion: 'failure'),
        ]),
      ]);
      expect(jsonDecode(failed.stdout), <String>[], reason: failed.stdout);
    });

    test('UT-GS2 (AC1 engine): a skipped scope job disqualifies the scope', () {
      final r = Process.runSync('bash', [
        _scopesSh,
        'green-scopes',
        _jobsJson([
          Job(
            'Build macOS arm64',
            labels: 'self-hosted,macos-m5',
            conclusion: 'skipped',
          ),
          Job('Build macOS CLI', labels: 'self-hosted,macos-m5'),
        ]),
      ]);
      expect(r.exitCode, 0, reason: r.stderr);
      expect(jsonDecode(r.stdout), <String>[], reason: r.stdout);
    });
  });

  group('UT-4 — classify-failures: infra-or-queue vs code-defect (T2)', () {
    String classify(List<Job> jobs) {
      final r = Process.runSync('bash', [
        _scopesSh,
        'classify-failures',
        _failRowsJson(jobs),
      ]);
      expect(r.exitCode, 0, reason: r.stderr);
      return r.stdout;
    }

    test('UT-4a (AC4): the v1.0.929 incident shape — pre-stage wait + '
        'gh-2718 gate failures are infra-or-queue', () {
      final out = classify([
        Job('macOS app set (pre-stage wait)', conclusion: 'failure'),
        Job(
          'macOS app set on the release (gh-2718 gate)',
          conclusion: 'failure',
        ),
      ]);
      final parsed = jsonDecode(out) as Map<String, dynamic>;
      expect(parsed['class'], 'infra-or-queue', reason: out);
      expect(parsed['assign_dev'], false, reason: out);
    });

    test('UT-4b: cancelled-at-timeout rows with zero failed steps are '
        'infra-or-queue', () {
      final out = classify([
        Job(
          'Build native binaries',
          labels: 'self-hosted,macos-m5',
          conclusion: 'cancelled',
        ),
        Job('binaries (smoke gate)', conclusion: 'cancelled'),
      ]);
      final parsed = jsonDecode(out) as Map<String, dynamic>;
      expect(parsed['class'], 'infra-or-queue', reason: out);
    });

    test('UT-4c: a deterministic failure row is code-defect even when '
        'other rows are infra; ci-sign provisioning waits are infra', () {
      final out = classify([
        Job('macOS app set (pre-stage wait)', conclusion: 'failure'),
        Job('Build macOS (debug)', conclusion: 'failure', failedSteps: 1),
        Job(
          'Provision signing via ci-sign (persistent host keychain)',
          conclusion: 'cancelled',
        ),
      ]);
      final parsed = jsonDecode(out) as Map<String, dynamic>;
      expect(parsed['class'], 'code-defect', reason: out);
      expect(parsed['assign_dev'], true, reason: out);
      expect(
        (parsed['infra'] as List).join(' '),
        contains('pre-stage wait'),
        reason: out,
      );
    });

    test('UT-4d: empty red set classifies none', () {
      final parsed = jsonDecode(classify(<Job>[])) as Map<String, dynamic>;
      expect(parsed['class'], 'none', reason: classify(<Job>[]));
    });
    test('UT-4e (gh-2893 review 🚨): the dispatcher reads rows from STDIN — '
        'the ci.yml ci-red-report production invocation shape', () {
      // ci.yml feeds `printf '%s' "$rows" | bash ci_red_scopes.sh
      // classify-failures`; before the fix the dispatcher read the
      // positional $2 only, stdin was discarded, and every production
      // train routed "none" (predicting class 'none' != infra-or-queue
      // here). Process.runSync has no stdin pipe — pipe through a shell
      // exactly the way the workflow does.
      final rows = _failRowsJson([
        Job('macOS app set (pre-stage wait)', conclusion: 'failure'),
      ]);
      final r = Process.runSync(
        'bash',
        ['-c', "printf '%s' '$rows' | bash $_scopesSh classify-failures"],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      expect(r.exitCode, 0, reason: r.stderr);
      final parsed = jsonDecode(r.stdout) as Map<String, dynamic>;
      expect(parsed['class'], 'infra-or-queue', reason: r.stdout);
      expect(parsed['assign_dev'], false, reason: r.stdout);
    });
  });

  group('UT — reconcile script (T4)', () {
    test('UT-1 (AC1): a train whose macos jobs were SKIPPED by the gate '
        'never clears the blocker', () {
      final stub = _install('rec-skipped')
        ..seedIssues([
          Issue(100, body: '${_marker(['macos'])}\nbody'),
        ])
        ..seedIssueAuthor(100, 'github-actions[bot]', 'NONE')
        ..seedRun(startedAt: _tGreen)
        ..seedJobs([
          Job(
            'Build macOS arm64',
            labels: 'self-hosted,macos-m5',
            conclusion: 'skipped',
          ),
          Job(
            'Build macOS CLI',
            labels: 'self-hosted,macos-m5',
            conclusion: 'skipped',
          ),
          Job('ci-red blocked-scope gate (gh-2872)'),
        ]);
      final rec = Reconcile.run(stub);
      expect(rec.exitCode, 0, reason: '${rec.stdoutText}\n${rec.stderrText}');
      expect(stub.closedAnyIssue, isFalse, reason: stub.log.join('\n'));
      expect(stub.commentedAnyIssue, isFalse, reason: stub.log.join('\n'));
      // the gate still blocks the scope (end of IT-1)
      final g = Gate.run(stub);
      expect(g.blocked('macos'), isTrue, reason: g.output);
    });

    test('UT-2 (AC2): real green execution posts a receipt and CLOSES the '
        'issue; the next gate run is unblocked', () {
      final stub = _install('rec-green')
        ..seedIssues([
          Issue(100, body: '${_marker(['macos'])}\nbody'),
        ])
        ..seedIssueAuthor(100, 'github-actions[bot]', 'NONE')
        ..seedRun(startedAt: _tGreen)
        ..seedJobs([
          Job('Build macOS arm64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS x86_64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS CLI', labels: 'self-hosted,macos-m5'),
          Job('Release macOS'),
          Job('ci-red blocked-scope gate (gh-2872)'),
        ]);
      final rec = Reconcile.run(stub);
      expect(rec.exitCode, 0, reason: '${rec.stdoutText}\n${rec.stderrText}');
      expect(stub.commentedAnyIssue, isTrue, reason: stub.log.join('\n'));
      expect(
        stub.bodyFiles.join('\n'),
        contains('✅'),
        reason: stub.log.join('\n'),
      );
      expect(stub.bodyFiles.join('\n'), contains('52999999999'));
      expect(stub.closedAnyIssue, isTrue, reason: stub.log.join('\n'));
      expect(
        stub.log.firstWhere((l) => l.contains(' issue close ')),
        contains('100'),
        reason: stub.log.join('\n'),
      );
      // the gate query is state=open — the issue just closed, so a fresh
      // read (fixture reseeded to the post-close reality) sees nothing
      stub.seedIssues(<Issue>[]);
      final g = Gate.run(stub);
      expect(g['blocked'], 'false', reason: g.output);
      expect(g['publish_fail_closed'], 'false', reason: g.output);
    });

    test('UT-3 (AC3): partial recovery narrows via a trusted mode:"replace" '
        'marker comment, never closes', () {
      final stub = _install('rec-partial')
        ..seedIssues([
          Issue(101, body: '${_marker(['macos', 'windows'])}\nbody'),
        ])
        ..seedIssueAuthor(101, 'github-actions[bot]', 'NONE')
        ..seedRun(startedAt: _tGreen)
        ..seedJobs([
          // windows proven green; macos skipped by the circuit breaker
          Job('Build Windows installer'),
          Job(
            'Build macOS arm64',
            labels: 'self-hosted,macos-m5',
            conclusion: 'skipped',
          ),
        ]);
      final rec = Reconcile.run(stub);
      expect(rec.exitCode, 0, reason: '${rec.stdoutText}\n${rec.stderrText}');
      expect(stub.closedAnyIssue, isFalse, reason: stub.log.join('\n'));
      final bodies = stub.bodyFiles.join('\n');
      expect(bodies, contains('"mode":"replace"'), reason: bodies);
      expect(bodies, contains('"scopes":["macos"]'), reason: bodies);
      // persist the posted comment (fixture choreography: the stub only
      // logs writes) and re-run the gate against the REAL posted payload
      stub.seedComments(101, [
        Comment(
          stub.bodyFiles.lastWhere(
            (l) => l.startsWith('<!-- fa-ci-red-scopes'),
          ),
          createdAt: _tGreen,
        ),
      ]);
      final g = Gate.run(stub);
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g.blocked('windows'), isFalse, reason: g.output);
    });

    test('UT-5 (AC5): untrusted spoofed replace markers never unblock the '
        'reconciler', () {
      final stub = _install('rec-spoof')
        ..seedIssues([
          Issue(102, body: '${_marker(['macos'])}\nbody'),
        ])
        ..seedIssueAuthor(102, 'github-actions[bot]', 'NONE')
        ..seedComments(102, [
          Comment(
            _marker(<String>[], run: 9, replace: true),
            authorLogin: 'drive-by',
            authorAssociation: 'NONE',
            createdAt: _tGreen,
          ),
        ])
        ..seedRun(startedAt: _tGreen)
        ..seedJobs([
          Job('Build macOS arm64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS CLI', labels: 'self-hosted,macos-m5'),
        ]);
      final rec = Reconcile.run(stub);
      expect(rec.exitCode, 0, reason: '${rec.stdoutText}\n${rec.stderrText}');
      // the issue is cleared by the REAL green proof (trusted body marker),
      // not by the spoof — close is expected; the narrowed comment must
      // not have been needed
      expect(stub.closedAnyIssue, isTrue, reason: stub.log.join('\n'));
    });

    test('UT-E1: a green run that STARTED before the last red marker '
        'never clears (strict run_started_at compare)', () {
      final stub = _install('rec-stale-green')
        ..seedIssues([
          Issue(105, body: '${_marker(['macos'])}\nbody', createdAt: _tRed),
        ])
        ..seedIssueAuthor(105, 'github-actions[bot]', 'NONE')
        ..seedRun(startedAt: '2026-12-29T09:00:00Z') // BEFORE the red marker
        ..seedJobs([
          Job('Build macOS arm64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS CLI', labels: 'self-hosted,macos-m5'),
        ]);
      final rec = Reconcile.run(stub);
      expect(rec.exitCode, 0, reason: '${rec.stdoutText}\n${rec.stderrText}');
      expect(stub.closedAnyIssue, isFalse, reason: stub.log.join('\n'));
      expect(stub.commentedAnyIssue, isFalse, reason: stub.log.join('\n'));
    });

    test('UT-E2: pinned / needs-human issues and untrusted-author issues '
        'are never auto-closed', () {
      final pinned = _install('rec-pinned')
        ..seedIssues([
          Issue(
            106,
            body: '${_marker(['macos'])}\nbody',
            labels: const ['ci-red', 'pinned'],
          ),
        ])
        ..seedIssueAuthor(106, 'github-actions[bot]', 'NONE')
        ..seedRun(startedAt: _tGreen)
        ..seedJobs([
          Job('Build macOS arm64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS CLI', labels: 'self-hosted,macos-m5'),
        ]);
      expect(Reconcile.run(pinned).exitCode, 0);
      expect(pinned.closedAnyIssue, isFalse, reason: pinned.log.join('\n'));

      final human = _install('rec-human')
        ..seedIssues([
          Issue(
            107,
            body: '${_marker(['macos'])}\nbody',
            authorLogin: 'somehuman',
          ),
        ])
        ..seedIssueAuthor(107, 'somehuman', 'CONTRIBUTOR')
        ..seedRun(startedAt: _tGreen)
        ..seedJobs([
          Job('Build macOS arm64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS CLI', labels: 'self-hosted,macos-m5'),
        ]);
      final rec = Reconcile.run(human);
      expect(rec.exitCode, 0, reason: rec.stderrText);
      expect(human.closedAnyIssue, isFalse, reason: human.log.join('\n'));
    });

    test('UT-E3: a GitHub API failure warns and exits 0 — reconciliation '
        'is best-effort and never reddens a green build', () {
      final stub = _install('rec-apifail')..seedApiFail();
      final rec = Reconcile.run(stub);
      expect(rec.exitCode, 0, reason: rec.stderrText);
      expect(rec.stderrText, contains('warning'), reason: rec.stderrText);
      expect(stub.closedAnyIssue, isFalse, reason: stub.log.join('\n'));
    });

    test('UT-rec-dry: --dry-run prints the intended action and writes '
        'nothing', () {
      final stub = _install('rec-dry')
        ..seedIssues([
          Issue(100, body: '${_marker(['macos'])}\nbody'),
        ])
        ..seedIssueAuthor(100, 'github-actions[bot]', 'NONE')
        ..seedRun(startedAt: _tGreen)
        ..seedJobs([
          Job('Build macOS arm64', labels: 'self-hosted,macos-m5'),
          Job('Build macOS CLI', labels: 'self-hosted,macos-m5'),
        ]);
      final rec = Reconcile.run(stub, dryRun: true);
      expect(rec.exitCode, 0, reason: rec.stderrText);
      expect(rec.stdoutText, contains('dry-run'), reason: rec.stdoutText);
      expect(rec.stdoutText, contains('#100'), reason: rec.stdoutText);
      expect(stub.closedAnyIssue, isFalse, reason: stub.log.join('\n'));
      expect(stub.commentedAnyIssue, isFalse, reason: stub.log.join('\n'));
    });
  });

  group('IT — end-to-end replay (T4/T5)', () {
    test('IT-1/IT-2: red issue → gate blocks → skipped train keeps it → '
        'green build-macos run closes it → gate unblocked', () {
      final stub = _install('it-replay')
        ..seedIssues([
          Issue(100, body: '${_marker(['macos'])}\nbody'),
        ])
        ..seedIssueAuthor(100, 'github-actions[bot]', 'NONE');

      // 1. the gate blocks macos on the next train
      var g = Gate.run(stub);
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g['publish_fail_closed'], 'true', reason: g.output);

      // 2. the BLOCKED train runs: macos jobs skipped → reconcile no-ops
      stub
        ..seedRun(startedAt: _tGreen)
        ..seedJobs([
          Job(
            'Build macOS arm64',
            labels: 'self-hosted,macos-m5',
            conclusion: 'skipped',
          ),
          Job(
            'Build macOS CLI',
            labels: 'self-hosted,macos-m5',
            conclusion: 'skipped',
          ),
        ]);
      final rec1 = Reconcile.run(stub);
      expect(rec1.exitCode, 0, reason: rec1.stderrText);
      expect(stub.closedAnyIssue, isFalse, reason: stub.log.join('\n'));
      g = Gate.run(stub);
      expect(g.blocked('macos'), isTrue, reason: g.output);

      // 3. the fixed train really builds macos → reconcile closes the issue
      stub.seedJobs([
        Job('Build macOS arm64', labels: 'self-hosted,macos-m5'),
        Job('Build macOS x86_64', labels: 'self-hosted,macos-m5'),
        Job('Build macOS CLI', labels: 'self-hosted,macos-m5'),
        Job('Release macOS'),
      ]);
      final rec2 = Reconcile.run(stub);
      expect(rec2.exitCode, 0, reason: rec2.stderrText);
      expect(stub.closedAnyIssue, isTrue, reason: stub.log.join('\n'));

      // 4. the gate no longer blocks (state=open query drops the issue)
      stub.seedIssues(<Issue>[]);
      g = Gate.run(stub);
      expect(g.blocked('macos'), isFalse, reason: g.output);
      expect(g['publish_fail_closed'], 'false', reason: g.output);
    });

    test('IT-3: multi-scope narrow replay — replace marker then gate '
        'reflects per-scope state', () {
      final stub = _install('it-narrow')
        ..seedIssues([
          Issue(101, body: '${_marker(['macos', 'windows'])}\nbody'),
        ])
        ..seedIssueAuthor(101, 'github-actions[bot]', 'NONE');

      var g = Gate.run(stub);
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g.blocked('windows'), isTrue, reason: g.output);

      // windows recovers while macos is still red/skipped
      stub
        ..seedRun(startedAt: _tGreen)
        ..seedJobs([Job('Build Windows installer')]);
      final rec = Reconcile.run(stub);
      expect(rec.exitCode, 0, reason: rec.stderrText);
      expect(stub.closedAnyIssue, isFalse, reason: stub.log.join('\n'));

      stub.seedComments(101, [
        Comment(
          stub.bodyFiles.lastWhere(
            (l) => l.startsWith('<!-- fa-ci-red-scopes'),
          ),
          createdAt: _tGreen,
        ),
      ]);
      g = Gate.run(stub);
      expect(g.blocked('macos'), isTrue, reason: g.output);
      expect(g.blocked('windows'), isFalse, reason: g.output);
      expect(g['blocked_scopes'], 'macos', reason: g.output);
    });
  });
}

String _jobsJson(List<Job> jobs) =>
    '[${jobs.map((j) => '{"n":${_jsonString(j.name)},"l":"${j.labels}","c":"${j.conclusion}"}').join(',')}]';

String _failRowsJson(List<Job> jobs) =>
    '[${jobs.map((j) => '{"n":${_jsonString(j.name)},"l":"${j.labels}","c":"${j.conclusion}","s":${j.failedSteps}}').join(',')}]';
