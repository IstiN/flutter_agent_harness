// gh-2830 — T6: scripts/release_train_gate.sh, the duplicate-train
// short-circuit (E5/one-tag-per-sha enforced INSIDE the train).
//
// Verified RCA (2026-12-25, the v1.0.909 incident): the second tag on
// 26946bbf was minted by a release-create on a nonexistent tag — a
// vector NO repo-side script runs before. The only hook that can stop
// such a train is the train itself: ci.yml's release-pending pre-check.
// This script is called from that step on tag-push AND release arms; a
// duplicate tag (an OLDER v* tag dereferencing to the SAME commit whose
// push train already ran or is running) ⇒ pending=false — every leg
// green-skips in seconds, the run stays green, the notice names the
// older tag and its train state.
//
// Fail-open: an API error or no-run shape yields pending=true (the full
// gate runs — the safety net stays; same contract as release-dedupe).
// Non-tag arms (schedule/dispatch/branch push) short-circuit before any
// API call.
import 'dart:io';

import 'package:test/test.dart';

final _root = Directory.systemTemp.createTempSync('ci-2830-rungate-');

class Gate {
  final String stubDir;
  final String outPath;
  late String exitCode;
  late String output;
  late String pending;
  late List<String> ghLog;
  Gate(this.stubDir) : outPath = '$stubDir/github_output';
}

Gate _install(
  String name, {
  required Map<String, String> env,
  void Function(String stubDir)? seed,
}) {
  final dir = Directory('${_root.path}/$name')..createSync(recursive: true);
  final bin = Directory('${dir.path}/bin')..createSync();
  final stubDir = dir.path;
  File('${bin.path}/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
{ printf 'gh'; for a in "$@"; do printf ' %s' "$a"; done; printf '\n'; } >> "$GH_STUB_DIR/gh.log"
jq_expr=""; prev=""
for arg in "$@"; do [ "$prev" = "--jq" ] && jq_expr="$arg"; prev="$arg"; done
if [ -f "$GH_STUB_DIR/api-fail" ]; then
  echo "gh: API failure (fixture)" >&2
  exit 1
fi
serve() { # $1 fixture file (JSON array — real gh applies --jq per page;
  #          a call without --jq wants the raw JSON back)
  if [ -f "$1" ]; then jq -r "${jq_expr:-.}" < "$1" 2>/dev/null; else echo '[]'; fi
}
case "$1 $2" in
  "run list"*)
    branch=""; event=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --branch) branch="$2"; shift 2 ;;
        --event) event="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    serve "$GH_STUB_DIR/runs-${branch:-default}.json"
    exit 0 ;;
  "api "*)
    for arg in "$@"; do
      case "$arg" in
        *"/tags"*) serve "$GH_STUB_DIR/tags.json"; exit 0 ;;
        *"/commits/"*)
          tag="${arg##*/}"
          f="$GH_STUB_DIR/commit-$tag.json"
          if [ -f "$f" ]; then
            jq -r "$jq_expr" < "$f" 2>/dev/null
          else
            # default: every fixture tag dereferences to the shared sha
            printf '{"sha": "%s"}' "${GATE_SHARED_SHA:-1111111111111111111111111111111111111111}" | jq -r "$jq_expr" 2>/dev/null
          fi
          exit 0 ;;
      esac
    done
    echo '{}'; exit 0 ;;
esac
echo "gh: unexpected invocation: $*" >&2
exit 1
''');
  Process.runSync('chmod', ['+x', '${bin.path}/gh']);
  seed?.call(stubDir);
  final r = Process.runSync(
    'bash',
    [
      '${Directory.current.path}/scripts/release_train_gate.sh',
      '$stubDir/github_output',
    ],
    environment: {
      ...env,
      'PATH': '${bin.path}:${Platform.environment['PATH'] ?? ''}',
      'GH_STUB_DIR': stubDir,
      'GH_TOKEN': 'stub-token',
      'GITHUB_REPOSITORY': 'OWNER/REPO',
    },
  );
  final g = Gate(stubDir);
  g.exitCode = '${r.exitCode}';
  g.output = '${r.stdout}\n${r.stderr}';
  final f = File(g.outPath);
  g.pending = f.existsSync()
      ? (RegExp(
              r'^pending=(\S+)$',
              multiLine: true,
            ).firstMatch(f.readAsStringSync())?.group(1) ??
            '')
      : '';
  g.ghLog = File('$stubDir/gh.log').existsSync()
      ? File('$stubDir/gh.log').readAsLinesSync()
      : <String>[];
  return g;
}

const sharedSha = '1111111111111111111111111111111111111111';

void main() {
  test('script exists with the exec bit', () {
    final f = File('scripts/release_train_gate.sh');
    expect(f.existsSync(), isTrue);
    expect(f.statSync().modeString()[2], 'x');
  });

  test(
    'duplicate of a FAILED train (the v1.0.909 shape) ⇒ pending=false + notice',
    () {
      final g = _install(
        'dup-failed',
        env: const {
          'EVENT_NAME': 'push',
          'GITHUB_REF_NAME': 'v1.0.909',
          'GITHUB_SHA': sharedSha,
        },
        seed: (stubDir) {
          File('$stubDir/tags.json').writeAsStringSync(
            '[{"name":"v1.0.907"},{"name":"v1.0.908"},{"name":"v1.0.909"}]\n',
          );
          File('$stubDir/runs-v1.0.908.json').writeAsStringSync(
            '[{"status":"completed","conclusion":"failure","event":"push"}]\n',
          );
        },
      );
      expect(g.exitCode, '0', reason: g.output);
      expect(g.pending, 'false', reason: g.output);
      expect(g.output, contains('v1.0.908'));
      expect(g.output, contains('gh-2830'));
      expect(
        g.ghLog.where((l) => l.contains('run list')),
        hasLength(1),
        reason: 'only the newest older same-sha tag is probed',
      );
    },
  );

  test('duplicate of an IN-FLIGHT train ⇒ pending=false', () {
    final g = _install(
      'dup-inflight',
      env: const {
        'EVENT_NAME': 'push',
        'GITHUB_REF_NAME': 'v1.0.909',
        'GITHUB_SHA': sharedSha,
      },
      seed: (stubDir) {
        File(
          '$stubDir/tags.json',
        ).writeAsStringSync('[{"name":"v1.0.908"},{"name":"v1.0.909"}]\n');
        File('$stubDir/runs-v1.0.908.json').writeAsStringSync(
          '[{"status":"in_progress","conclusion":null,"event":"push"}]\n',
        );
      },
    );
    expect(g.exitCode, '0', reason: g.output);
    expect(g.pending, 'false', reason: g.output);
    expect(g.output, contains('IN FLIGHT'));
  });

  test(
    'duplicate of a GREEN train ⇒ pending=false too (one train per sha)',
    () {
      final g = _install(
        'dup-green',
        env: const {
          'EVENT_NAME': 'push',
          'GITHUB_REF_NAME': 'v1.0.909',
          'GITHUB_SHA': sharedSha,
        },
        seed: (stubDir) {
          File(
            '$stubDir/tags.json',
          ).writeAsStringSync('[{"name":"v1.0.908"},{"name":"v1.0.909"}]\n');
          File('$stubDir/runs-v1.0.908.json').writeAsStringSync(
            '[{"status":"completed","conclusion":"success","event":"push"}]\n',
          );
        },
      );
      expect(g.pending, 'false', reason: g.output);
    },
  );

  test('different sha ⇒ pending=true (untouched), the normal train runs', () {
    final g = _install(
      'fresh-sha',
      env: const {
        'EVENT_NAME': 'push',
        'GITHUB_REF_NAME': 'v1.0.909',
        'GITHUB_SHA': '2222222222222222222222222222222222222222',
        'GATE_SHARED_SHA': sharedSha,
      },
      seed: (stubDir) {
        File(
          '$stubDir/tags.json',
        ).writeAsStringSync('[{"name":"v1.0.908"},{"name":"v1.0.909"}]\n');
      },
    );
    expect(g.pending, 'true', reason: g.output);
    expect(g.output, isNot(contains('gh-2830: refusing')));
  });

  test(
    'older same-sha tag with NO train (API-minted) ⇒ fail-open pending=true',
    () {
      final g = _install(
        'no-train',
        env: const {
          'EVENT_NAME': 'push',
          'GITHUB_REF_NAME': 'v1.0.909',
          'GITHUB_SHA': sharedSha,
        },
        seed: (stubDir) {
          File(
            '$stubDir/tags.json',
          ).writeAsStringSync('[{"name":"v1.0.908"},{"name":"v1.0.909"}]\n');
          File('$stubDir/runs-v1.0.908.json').writeAsStringSync('[]\n');
        },
      );
      expect(g.pending, 'true', reason: g.output);
    },
  );

  test('API error ⇒ fail-open pending=true + warning (never reddens)', () {
    final g = _install(
      'api-fail',
      env: const {
        'EVENT_NAME': 'push',
        'GITHUB_REF_NAME': 'v1.0.909',
        'GITHUB_SHA': sharedSha,
      },
      seed: (stubDir) => File('$stubDir/api-fail').writeAsStringSync('1'),
    );
    expect(g.exitCode, '0', reason: g.output);
    expect(g.pending, 'true', reason: g.output);
    expect(g.output, contains('::warning::'));
  });

  test(
    'non-tag arms short-circuit before any API call (schedule/dispatch)',
    () {
      for (final entry in [
        const {'EVENT_NAME': 'schedule'},
        const {'EVENT_NAME': 'workflow_dispatch'},
        const {'EVENT_NAME': 'push', 'GITHUB_REF_NAME': 'refs/heads/pr-1'},
      ]) {
        final g = _install('arm-${entry['EVENT_NAME']}', env: entry);
        expect(g.pending, 'true', reason: g.output);
        expect(g.ghLog, isEmpty, reason: 'no API call on a non-tag arm');
      }
    },
  );

  test(
    'release arm (the published twin of a duplicate tag) ⇒ pending=false',
    () {
      final g = _install(
        'release-arm',
        env: const {
          'EVENT_NAME': 'release',
          'GITHUB_REF_NAME': 'v1.0.909',
          'GITHUB_SHA': sharedSha,
        },
        seed: (stubDir) {
          File(
            '$stubDir/tags.json',
          ).writeAsStringSync('[{"name":"v1.0.908"},{"name":"v1.0.909"}]\n');
          File('$stubDir/runs-v1.0.908.json').writeAsStringSync(
            '[{"status":"completed","conclusion":"failure","event":"push"}]\n',
          );
        },
      );
      expect(g.pending, 'false', reason: g.output);
    },
  );

  test(
    'wiring: ci.yml release-pending checks out and runs the gate on tag/release arms',
    () {
      final ci = File('.github/workflows/ci.yml').readAsStringSync();
      expect(ci, contains('release_train_gate.sh'));
      // The release-pending job's checkout must cover the tag/release arms
      // (a hosted runner has no scripts/ — the gh-1625 exit-127 class).
      final pendingJob = ci.indexOf('release-pending');
      final checkoutBlock = ci.indexOf(
        "if: github.event_name == 'schedule'",
        pendingJob,
      );
      expect(
        checkoutBlock,
        greaterThan(0),
        reason: 'the schedule-only checkout exists',
      );
      expect(
        ci.indexOf('release_train_gate.sh'),
        greaterThan(pendingJob),
        reason: 'the gate call lives in the release-pending step',
      );
    },
  );
}
