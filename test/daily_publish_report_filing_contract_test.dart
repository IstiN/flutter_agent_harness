// gh-3223 — daily-publish filing contract: a cancelled run must not fan out
// into one issue per leg, and NO auto-filer may hand a fresh issue to the
// factory (ai-teammate) at create time. Incident 53260765343: whole-run
// cancellation → 7 issues in a minute, each --assignee ai-teammate → 3
// parallel duplicate fix PRs.
//
// Contract pinned here (behavioral, stubbed-gh in the
// daily_publish_report_signal_test.dart style):
//   AC1  whole-run cancellation (ALL six legs cancelled + plan not failed)
//        → zero issues, zero comments, zero assignees, ⏹ rows, ::notice,
//        exit 0 — the next daily re-runs the legs;
//   AC2  one real leg failure → exactly ONE issue created WITHOUT assignee
//        (labels bug + daily-publish + needs-triage); a second red run with
//        the same normalized signature assigns ai-teammate exactly once
//        (idempotent — a third run adds nothing);
//   AC3  ≥2 failing entries in one run (legs and/or plan) → ONE consolidated
//        issue `[daily-publish] run <id>: N legs failed` with per-leg
//        digest sections, unassigned; per-leg open issues still comment;
//   AC4  a cancelled entry never produces an assignee (mixed runs included);
//        consolidated issues are never auto-assigned (triage splits them);
//   T4   scripts/issue_assign_if_confirmed.sh is the only assignment path:
//        --cancelled never assigns; create/confirm assign iff a signature is
//        present (idempotent); triage-label assigns iff `triage:confirmed`;
//   T5–T8 static shape: NO issue-create line in any auto-filer carries
//        --assignee, and every filer routes assignment through the gate.
//
// Predicted RED before the fix (recorded per TDD):
//   AC1 — current script files one issue per cancelled leg: created != 0.
//   AC2 — current create call carries `--assignee ai-teammate`; no gate.
//   AC3 — current script files one issue PER failing leg (2 creates).
//   T4  — scripts/issue_assign_if_confirmed.sh does not exist (bootstrap:
//         file-not-found is the predicted first failure on the new site).
//   T5–T8 — filers carry create-time --assignee today.
library;

import 'dart:io';

import 'package:test/test.dart';

final _fixtureRoot = Directory.systemTemp.createTempSync('filing-contract-');

/// Failing pub.dev log with a clear signal — same normalized signature
/// across runs (the 2nd-red-run confirmation key).
const _pubdevLog = '''
Publishing flutter_agent_harness 0.1.497 to https://pub.dev:
Uploading...
Message from server: CHANGELOG.md exceeds the maximum content length (262144 bytes)
''';

/// A DIFFERENT clear failure (CLI leg) — different signature.
const _cliLog = '''
Leg: CLI + macOS desktop\tBuild\t2026-10-10T05:20:00.0000000Z ::error::CLI build failed: clang error (gh-3223 fixture)
''';

/// A noise-only failure: no signal line at all → NO error signature
/// (the no-verdict shape — must stay unassigned).
final _noiseLog = List<String>.generate(
  30,
  (i) => 'progress line ${i + 1}: checking repository state',
).join('\n');

class RunResult {
  RunResult(
    this.exitCode,
    this.output,
    this.summary,
    this.ghLog,
    this.createdBodies,
    this.createArgs,
    this.comments,
    this.dir,
  );

  final int exitCode;
  final String output;
  final String summary;
  final List<String> ghLog; // every stubbed gh invocation
  final List<String> createdBodies; // one per issue create (body content)
  final List<String> createArgs; // one per issue create (full arg string)
  final String comments;
  final String dir;

  bool get created => createdBodies.isNotEmpty;
  int get createCount => createdBodies.length;

  /// The create invocations that carried --assignee (contract: always empty).
  List<String> get createsWithAssignee =>
      createArgs.where((a) => a.contains('--assignee')).toList();

  /// issue edit invocations adding an assignee (the gate's only write).
  List<String> get assignCalls =>
      ghLog.where((l) => l.contains('--add-assignee')).toList();
}

/// One stubbed-gh sandbox. The stub logs every invocation, copies each
/// issue-create body to created-N.md, records create args, and keeps a
/// runtime state file so `issue view` sees CREATED issues (and assignee
/// updates from `issue edit --add-assignee` — the gate's idempotency).
void _installStub(String bin) {
  File('$bin/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
# gh-3223 fixture stub. Fixtures in $GH_STUB_DIR:
#   run-<id>.json, failed-log-<id>.txt, failed-log-job-<id>.txt,
#   search.json, issues.json (pre-existing open issues),
#   state-issues.json (runtime: created issues + assignee updates)
echo "$*" >> "$GH_LOG_FILE"
cmd="$1"; shift || true
state="$GH_STUB_DIR/state-issues.json"
[ -f "$state" ] || echo '[]' > "$state"
case "$cmd" in
  label) exit 0 ;;
  run)
    sub="$1"; shift || true
    if [ "$sub" != "view" ]; then
      echo "stub: unexpected gh invocation: run $sub $*" >&2; exit 1
    fi
    id=""; job=""; jqf=""; mode="json"
    while [ $# -gt 0 ]; do
      case "$1" in
        --job) job="$2"; shift 2 ;;
        --jq) jqf="$2"; shift 2 ;;
        --repo|--ref) shift 2 ;;
        --json) shift 2 ;;
        --log|--log-failed) mode="log"; shift ;;
        -*) shift ;;
        *) id="$1"; shift ;;
      esac
    done
    if [ "$mode" = "log" ]; then
      if [ -n "$job" ]; then f="$GH_STUB_DIR/failed-log-job-$job.txt"
      else f="$GH_STUB_DIR/failed-log-$id.txt"; fi
      [ -f "$f" ] && cat "$f"
      exit 0
    fi
    f="$GH_STUB_DIR/run-$id.json"
    [ -f "$f" ] || { echo "stub: no fixture $f" >&2; exit 1; }
    if [ -n "$jqf" ]; then jq -r "$jqf" "$f"; else cat "$f"; fi
    ;;
  search)
    sub="$1"; shift || true
    if [ "$sub" != "issues" ]; then
      echo "stub: unexpected gh invocation: search $sub $*" >&2; exit 1
    fi
    jqf="."
    while [ $# -gt 0 ]; do
      case "$1" in
        --jq) jqf="$2"; shift 2 ;;
        --repo|--state|--match|--limit) shift 2 ;;
        --json) shift 2 ;;
        *) shift ;;
      esac
    done
    f="$GH_STUB_DIR/search.json"
    [ -f "$f" ] || { echo "stub: no search.json fixture" >&2; exit 1; }
    jq -r "$jqf" "$f"
    ;;
  issue)
    sub="$1"; shift || true
    case "$sub" in
      list)
        jqf="."; argname=""; argval=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --jq) jqf="$2"; shift 2 ;;
            --arg) argname="$2"; argval="$3"; shift 3 ;;
            --repo|--state|--label|--limit) shift 2 ;;
            --json) shift 2 ;;
            *) shift ;;
          esac
        done
        f="$GH_STUB_DIR/issues.json"
        if [ -f "$f" ]; then
          if [ -n "$argname" ]; then
            jq -r --arg "$argname" "$argval" "$jqf" "$f"
          else
            jq -r "$jqf" "$f"
          fi
        else echo '[]' | jq -r "$jqf"; fi
        ;;
      view)
        num="$1"; shift || true
        jqf=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --jq) jqf="$2"; shift 2 ;;
            --repo|--json) shift 2 ;;
            *) shift ;;
          esac
        done
        obj=$(jq --argjson n "$num" '[.[] | select(.number == $n)][0]' "$state")
        if [ "$obj" = "null" ] && [ -f "$GH_STUB_DIR/issues.json" ]; then
          obj=$(jq --argjson n "$num" '[.[] | select(.number == $n)][0]' "$GH_STUB_DIR/issues.json")
        fi
        if [ "$obj" = "null" ]; then
          echo "stub: issue view $num — not in state or fixture" >&2; exit 1
        fi
        obj=$(jq '.assignees = (.assignees // []) | .labels = (.labels // [])' <<< "$obj")
        if [ -n "$jqf" ]; then jq -r "$jqf" <<< "$obj"; else echo "$obj"; fi
        ;;
      create)
        printf '%s\n' "$*" >> "$GH_STUB_DIR/create-args.log"
        body=""; title=""; labels=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --body-file) body="$2"; shift 2 ;;
            --title) title="$2"; shift 2 ;;
            --label) labels="$labels $2"; shift 2 ;;
            *) shift ;;
          esac
        done
        n=$(( $(jq 'map(.number) | max // 98' "$state") + 1 ))
        [ -f "$body" ] && cp "$body" "$GH_STUB_DIR/created-$n.md"
        labels_json="[]"
        if [ -n "$labels" ]; then
          labels_json=$(printf '%s\n' $labels | jq -Rs 'split("\n")[:-1] | map({name: .})')
        fi
        jq --argjson n "$n" --arg t "$title" --argjson l "$labels_json" \
          '. + [{"number": $n, "title": $t, "body": "", "assignees": [], "labels": $l}]' \
          "$state" > "$state.tmp" && mv "$state.tmp" "$state"
        echo "https://github.com/OWNER/REPO/issues/$n"
        ;;
      comment)
        num="$1"; shift || true
        body=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --body-file) body="$2"; shift 2 ;;
            --body) body="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        if [ -n "$body" ]; then
          { echo "── comment on #$num ──"
            if [ -f "$body" ]; then cat "$body"; else printf '%s\n' "$body"; fi
          } >> "$GH_STUB_DIR/comments.md"
        fi
        ;;
      edit)
        num="$1"; shift || true
        add=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --add-assignee) add="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        if [ -n "$add" ]; then
          jq --argjson n "$num" --arg a "$add" \
            'map(if .number == $n then .assignees = ((.assignees // []) + [{"login": $a}] | unique) else . end)' \
            "$state" > "$state.tmp" && mv "$state.tmp" "$state"
        fi
        ;;
      close) : ;;
      *) echo "stub: unexpected gh invocation: issue $sub $*" >&2; exit 1 ;;
    esac
    ;;
  *) echo "stub: unexpected gh invocation: $cmd $*" >&2; exit 1 ;;
esac
''');
  Process.runSync('chmod', ['+x', '$bin/gh']);
}

/// Runs scripts/daily_publish_report.sh. All legs default to `skipped`;
/// pubdev success override defaults to up-to-date. Same env wiring as the
/// signal test (DAILY_PUBLISH_ASSIGNEE set — the gate's default source).
RunResult runReport(
  String name, {
  Map<String, String> legResults = const {},
  Map<String, String> legUrls = const {},
  Map<String, String> fixtures = const {},
  String planResult = 'success',
  String pubdevStatusOverride = 'up-to-date',
}) {
  final dir =
      '${_fixtureRoot.path}/$name-${DateTime.now().microsecondsSinceEpoch}';
  Directory('$dir/bin').createSync(recursive: true);
  _installStub('$dir/bin');
  File('$dir/state-issues.json').writeAsStringSync('[]');
  fixtures.forEach((k, v) => File('$dir/$k').writeAsStringSync(v));

  final env = <String, String>{
    'PATH': '$dir/bin:${Platform.environment['PATH']}',
    'GITHUB_REPOSITORY': 'OWNER/REPO',
    'GITHUB_RUN_ID': '555',
    'GITHUB_SERVER_URL': 'https://github.com',
    'GH_TOKEN': 'stub',
    'GH_STUB_DIR': dir,
    'GH_LOG_FILE': '$dir/gh.log',
    'GITHUB_STEP_SUMMARY': '$dir/summary.md',
    'NEXT_TAG': 'v9.9.9',
    'DAILY_PUBLISH_ASSIGNEE': 'ai-teammate',
    'PLAN_RESULT': planResult,
    for (final leg in const [
      'TESTFLIGHT',
      'PLAY',
      'PUBDEV',
      'CLI',
      'WEBSITE',
      'ADDIN',
    ])
      'LEG_$leg': legResults[leg.toLowerCase()] ?? 'skipped',
    ...legUrls.map((k, v) => MapEntry('LEG_${k.toUpperCase()}_URL', v)),
    if (legResults['pubdev'] == 'success') ...{
      'LEG_PUBDEV_PUBSPEC': '0.1.497',
      'LEG_PUBDEV_PUBLISHED': '0.1.496',
      'LEG_PUBDEV_STATUS': pubdevStatusOverride,
    },
  };

  final res = Process.runSync(
    'bash',
    [File('scripts/daily_publish_report.sh').absolute.path],
    workingDirectory: dir,
    environment: env,
  );
  final created = <String>[];
  final createdFiles = Directory(dir)
      .listSync()
      .whereType<File>()
      .where((f) => f.path.contains('/created-'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in createdFiles) {
    created.add(f.readAsStringSync());
  }
  String read(String f) =>
      File('$dir/$f').existsSync() ? File('$dir/$f').readAsStringSync() : '';
  List<String> lines(String f) {
    final content = read(f);
    if (content.isEmpty) return <String>[];
    final ls = content.split('\n');
    return ls..removeLast(); // trailing newline
  }

  return RunResult(
    res.exitCode,
    '${res.stdout}${res.stderr}',
    read('summary.md'),
    lines('gh.log'),
    created,
    lines('create-args.log'),
    read('comments.md'),
    dir,
  );
}

void main() {
  // ── AC1 — whole-run cancellation files NOTHING (53260765343 shape) ──────
  group('AC1 — whole-run cancellation gate', () {
    const allCancelled = {
      'testflight': 'cancelled',
      'play': 'cancelled',
      'pubdev': 'cancelled',
      'cli': 'cancelled',
      'website': 'cancelled',
      'addin': 'cancelled',
    };

    test(
      'all six legs cancelled + plan cancelled → zero issues, exit 0, notice',
      () {
        final r = runReport(
          'whole-run-cancel',
          legResults: allCancelled,
          planResult: 'cancelled',
        );
        expect(
          r.createCount,
          0,
          reason:
              'a whole-run cancellation must file NOTHING (incident '
              '53260765343): ${r.createArgs}',
        );
        expect(r.comments, isEmpty, reason: 'no comments either');
        expect(r.assignCalls, isEmpty);
        expect(r.exitCode, 0, reason: r.output);
        expect(r.output, contains('::notice::'));
        expect(r.summary, contains('⏹'));
        expect(r.ghLog.where((l) => l.contains('issue create')), isEmpty);
      },
    );

    test('all legs cancelled + plan FAILED → not whole-run: plan files '
        '(single unassigned issue)', () {
      final r = runReport(
        'whole-run-plan-failed',
        legResults: allCancelled,
        planResult: 'failure',
      );
      expect(r.createCount, 1, reason: 'the plan failure is a real verdict');
      expect(r.createsWithAssignee, isEmpty, reason: 'never assign at create');
      expect(r.createdBodies.single, contains('**Leg:** `plan`'));
      expect(r.exitCode, isNot(0));
    });

    test('one cancelled leg alone is NOT whole-run → files (digest kept), '
        'unassigned', () {
      final r = runReport(
        'single-cancelled',
        legResults: const {'testflight': 'cancelled'},
        fixtures: const {'failed-log-job-11.txt': 'mid-checkout kill point'},
      );
      expect(r.createCount, 1, reason: r.output);
      expect(r.createsWithAssignee, isEmpty);
      expect(r.createdBodies.single, contains('cancelled'));
      expect(r.exitCode, isNot(0));
    });
  });

  // ── AC2 — unassigned at create; assignee only via confirmation ──────────
  group('AC2 — unassigned at create, confirmation gate assigns', () {
    test('one real leg failure → exactly one issue, NO assignee, '
        'needs-triage label, no assign call', () {
      final r = runReport(
        'single-failure',
        legResults: const {'pubdev': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
        },
        fixtures: {'failed-log-777.txt': _pubdevLog, 'search.json': '[]'},
      );
      expect(r.createCount, 1, reason: r.output);
      expect(r.createsWithAssignee, isEmpty, reason: '\$r.createArgs');
      expect(r.createArgs.single, contains('--label needs-triage'));
      expect(r.createArgs.single, contains('--label bug'));
      expect(r.createArgs.single, contains('--label daily-publish'));
      expect(
        r.createArgs.single,
        contains('[daily-publish] pubdev leg failed'),
        reason: 'single-entry filing keeps the per-leg title '
            '(inject-failure drill contract)',
      );
      expect(r.assignCalls, isEmpty, reason: 'no confirmation yet');
      expect(r.exitCode, isNot(0));
    });

    test('a no-verdict failure (no error signature) files unassigned and '
        'never assigns', () {
      final r = runReport(
        'no-sig-failure',
        legResults: const {'website': 'failure'},
        legUrls: const {
          'website': 'https://github.com/OWNER/REPO/actions/runs/889',
        },
        fixtures: {'failed-log-889.txt': _noiseLog, 'search.json': '[]'},
      );
      expect(r.createCount, 1);
      expect(r.createsWithAssignee, isEmpty);
      expect(r.assignCalls, isEmpty, reason: 'empty signature = no verdict');
    });

    test('second red run with the SAME signature → gate assigns exactly '
        'once; a third run adds nothing (idempotent)', () {
      final searchHit = '[{"number": 99}]';
      // Run 1: fresh failure → issue #99, unassigned.
      final run1 = runReport(
        'confirm-run1',
        legResults: const {'pubdev': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
        },
        fixtures: {'failed-log-777.txt': _pubdevLog, 'search.json': '[]'},
      );
      expect(run1.createCount, 1);
      expect(run1.assignCalls, isEmpty);

      // Run 2: same signature red again on a DIFFERENT run (child 888) →
      // the sig-dedup comment path + confirmation assign, exactly once.
      final run2 = runReport(
        'confirm-run2',
        legResults: const {'pubdev': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/888',
        },
        fixtures: {
          'failed-log-888.txt': _pubdevLog,
          'search.json': searchHit,
          'issues.json':
              '[{"number": 99, "title": "[daily-publish] pubdev leg failed", '
              '"body": "stale digest", "assignees": [], "labels": []}]',
        },
      );
      expect(run2.created, isFalse, reason: 'sig dedup must suppress');
      expect(run2.comments, contains('── comment on #99 ──'));
      expect(
        run2.assignCalls,
        hasLength(1),
        reason:
            'the confirmation gate assigns ai-teammate exactly once:\n'
            '${run2.ghLog.join('\n')}',
      );
      expect(run2.assignCalls.single, contains('issue edit 99'));
      expect(run2.assignCalls.single, contains('ai-teammate'));

      // Run 3: same signature again → already assigned → no new assign call.
      final run3 = runReport(
        'confirm-run3',
        legResults: const {'pubdev': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/889',
        },
        fixtures: {
          'failed-log-889.txt': _pubdevLog,
          'search.json': searchHit,
          'issues.json':
              '[{"number": 99, "title": "[daily-publish] pubdev leg failed", '
              '"body": "stale digest", "assignees": [{"login": '
              '"ai-teammate"}], "labels": []}]',
        },
      );
      expect(run3.assignCalls, isEmpty, reason: 'idempotent: ${run3.ghLog}');
    });

    test('a signature matching an open CONSOLIDATED issue comments but '
        'never assigns (multi-root → triage splits first)', () {
      final r = runReport(
        'confirm-consolidated',
        legResults: const {'pubdev': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
        },
        fixtures: {
          'failed-log-777.txt': _pubdevLog,
          'search.json': '[{"number": 90}]',
          'issues.json':
              '[{"number": 90, "title": "[daily-publish] run 554: 2 legs '
              'failed", "body": "old consolidated digest", "assignees": [], '
              '"labels": []}]',
        },
      );
      expect(r.created, isFalse);
      expect(r.comments, contains('── comment on #90 ──'));
      expect(r.assignCalls, isEmpty, reason: r.output);
    });
  });

  // ── AC3 — one issue per run ─────────────────────────────────────────────
  group('AC3 — consolidated filing per run', () {
    test('two legs failing → ONE consolidated issue, unassigned', () {
      final r = runReport(
        'two-legs',
        legResults: const {'pubdev': 'failure', 'cli': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
          'cli': 'https://github.com/OWNER/REPO/actions/runs/890',
        },
        fixtures: {
          'failed-log-777.txt': _pubdevLog,
          'failed-log-890.txt': _cliLog,
          'search.json': '[]',
        },
      );
      expect(
        r.createCount,
        1,
        reason: 'two failing legs must NOT fan out: ${r.createArgs}',
      );
      expect(r.createArgs.single, contains('[daily-publish] run 555: 2 legs failed'));
      expect(r.createArgs.single, contains('--label needs-triage'));
      expect(r.createsWithAssignee, isEmpty);
      expect(r.createdBodies.single, contains('### pubdev'));
      expect(r.createdBodies.single, contains('### cli'));
      expect(
        r.createdBodies.single,
        contains('daily-publish-sig: CHANGELOG.md exceeds'),
        reason: 'per-leg signature markers stay machine-matchable',
      );
      expect(r.assignCalls, isEmpty);
      expect(r.exitCode, isNot(0));
    });

    test('plan + one leg → consolidated (N=2, plan section present)', () {
      final r = runReport(
        'plan-plus-leg',
        legResults: const {'pubdev': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
        },
        planResult: 'failure',
        fixtures: {
          'failed-log-777.txt': _pubdevLog,
          'failed-log-job-22.txt': _cliLog,
          'search.json': '[]',
        },
      );
      expect(r.createCount, 1, reason: '\$r.createArgs');
      expect(r.createArgs.single, contains('[daily-publish] run 555: 2 legs failed'));
      expect(r.createdBodies.single, contains('### plan'));
      expect(r.createdBodies.single, contains('### pubdev'));
    });

    test('both legs have open per-leg issues → comments only, nothing filed',
        () {
      final r = runReport(
        'per-leg-dedup',
        legResults: const {'pubdev': 'failure', 'cli': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
          'cli': 'https://github.com/OWNER/REPO/actions/runs/890',
        },
        fixtures: {
          'failed-log-777.txt': _pubdevLog,
          'failed-log-890.txt': _cliLog,
          'search.json': '[]',
          'issues.json':
              '[{"number": 140, "title": "[daily-publish] pubdev leg failed"},'
              '{"number": 141, "title": "[daily-publish] cli leg failed"}]',
        },
      );
      expect(r.createCount, 0, reason: '\$r.createArgs');
      expect(r.comments, contains('── comment on #140 ──'));
      expect(r.comments, contains('── comment on #141 ──'));
    });
  });

  // ── AC4 — cancelled never assigns; consolidated never assigns ───────────
  group('AC4 — cancelled entries never produce an assignee', () {
    test('mixed run: one failure + one cancelled → consolidated issue, '
        'zero assign calls anywhere', () {
      final r = runReport(
        'mixed-run',
        legResults: const {'pubdev': 'failure', 'cli': 'cancelled'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
        },
        fixtures: {
          'failed-log-777.txt': _pubdevLog,
          'failed-log-job-13.txt': 'mid-build kill point',
          'search.json': '[]',
        },
      );
      expect(r.createCount, 1, reason: '\$r.createArgs');
      expect(r.createdBodies.single, contains('### cli'));
      expect(r.createdBodies.single, contains('cancelled'));
      expect(r.createsWithAssignee, isEmpty);
      expect(r.assignCalls, isEmpty, reason: r.output);
    });
  });

  // ── T4 — scripts/issue_assign_if_confirmed.sh unit contract ────────────
  group('T4 — issue_assign_if_confirmed.sh gate', () {
    late String bin;
    setUp(() {
      final dir = '${_fixtureRoot.path}/gate-${DateTime.now().microsecondsSinceEpoch}';
      Directory('$dir/bin').createSync(recursive: true);
      bin = dir;
      File('$bin/bin/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG_FILE"
cmd="$1"; shift || true
state="$GH_STUB_DIR/state-issues.json"
[ -f "$state" ] || echo '[]' > "$state"
case "$cmd" in
  label) exit 0 ;;
  issue)
    sub="$1"; shift || true
    case "$sub" in
      view)
        num="$1"; shift || true
        jqf=""
        while [ $# -gt 0 ]; do
          case "$1" in --jq) jqf="$2"; shift 2 ;; --repo|--json) shift 2 ;; *) shift ;; esac
        done
        obj=$(jq --argjson n "$num" '[.[] | select(.number == $n)][0]' "$state")
        if [ "$obj" = "null" ] && [ -f "$GH_STUB_DIR/issues.json" ]; then
          obj=$(jq --argjson n "$num" '[.[] | select(.number == $n)][0]' "$GH_STUB_DIR/issues.json")
        fi
        [ "$obj" = "null" ] && { echo "stub: no issue $num" >&2; exit 1; }
        obj=$(jq '.assignees = (.assignees // []) | .labels = (.labels // [])' <<< "$obj")
        if [ -n "$jqf" ]; then jq -r "$jqf" <<< "$obj"; else echo "$obj"; fi
        ;;
      edit)
        num="$1"; shift || true
        add=""
        while [ $# -gt 0 ]; do
          case "$1" in --add-assignee) add="$2"; shift 2 ;; *) shift ;; esac
        done
        if [ -n "$add" ]; then
          # seed from the fixture when the issue only exists there (GitHub
          # reality: pre-existing issues are assignable without a create)
          if [ "$(jq --argjson n "$num" '[.[] | select(.number == $n)] | length' "$state")" = "0" ] && [ -f "$GH_STUB_DIR/issues.json" ]; then
            jq --argjson n "$num" '. + [.[] | select(.number == $n)]' \
              "$GH_STUB_DIR/issues.json" > "$state.tmp" && mv "$state.tmp" "$state"
          fi
          jq --argjson n "$num" --arg a "$add" \
            'map(if .number == $n then .assignees = ((.assignees // []) + [{"login": $a}] | unique) else . end)' \
            "$state" > "$state.tmp" && mv "$state.tmp" "$state"
        fi
        ;;
      *) echo "stub: unexpected issue $sub" >&2; exit 1 ;;
    esac
    ;;
  *) echo "stub: unexpected gh $cmd" >&2; exit 1 ;;
esac
''');
      Process.runSync('chmod', ['+x', '$bin/bin/gh']);
      File('$bin/state-issues.json').writeAsStringSync('[]');
    });

    RunResult runGate(
      List<String> args, {
      Map<String, String> fixtures = const {},
    }) {
      fixtures.forEach((k, v) => File('$bin/$k').writeAsStringSync(v));
      // per-call log reset (the STATE file persists — that is the point of
      // the idempotency assertions)
      final logFile = File('$bin/gh.log');
      if (logFile.existsSync()) logFile.deleteSync();
      final res = Process.runSync(
        'bash',
        ['scripts/issue_assign_if_confirmed.sh', ...args],
        workingDirectory: Directory.current.path,
        environment: {
          'PATH': '$bin/bin:${Platform.environment['PATH']}',
          'GITHUB_REPOSITORY': 'OWNER/REPO',
          'GH_TOKEN': 'stub',
          'GH_STUB_DIR': bin,
          'GH_LOG_FILE': '$bin/gh.log',
          'DAILY_PUBLISH_ASSIGNEE': 'ai-teammate',
        },
      );
      final log = File('$bin/gh.log').existsSync()
          ? File('$bin/gh.log').readAsLinesSync()
          : <String>[];
      return RunResult(
        res.exitCode,
        '${res.stdout}${res.stderr}',
        '',
        log,
        [],
        [],
        '',
        bin,
      );
    }

    test('--cancelled → never assigns, exit 0', () {
      final r = runGate(
[        '7', '--reason', 'create', '--signature', 'boom', '--cancelled'],
        fixtures: {
          'issues.json':
              '[{"number": 7, "title": "x", "assignees": [], "labels": []}]',
        },
      );
      expect(r.assignCalls, isEmpty);
      expect(r.exitCode, 0, reason: r.output);
    });

    test('--reason create with a signature assigns once, then idempotent', () {
      File('$bin/issues.json').writeAsStringSync(
        '[{"number": 7, "title": "x", "assignees": [], "labels": []}]',
      );
      final r1 = runGate(['7', '--reason', 'create', '--signature', 'server said no']);
      expect(r1.assignCalls, hasLength(1), reason: 'output: ${r1.output}\nlog: ${r1.ghLog}');
      expect(r1.assignCalls.single, contains('issue edit 7'));
      expect(r1.exitCode, 0);
      // Second call: already assigned → no-op (still exactly one edit call).
      final r2 = runGate(['7', '--reason', 'create', '--signature', 'server said no']);
      expect(r2.assignCalls, isEmpty, reason: '${r2.ghLog}');
      expect(r2.exitCode, 0);
    });

    test('--reason create without a signature stays unassigned', () {
      final r = runGate(
[        '7', '--reason', 'create'],
        fixtures: {
          'issues.json':
              '[{"number": 7, "title": "x", "assignees": [], "labels": []}]',
        },
      );
      expect(r.assignCalls, isEmpty);
      expect(r.exitCode, 0);
    });

    test('--reason confirm without a signature stays unassigned', () {
      final r = runGate(
[        '7', '--reason', 'confirm'],
        fixtures: {
          'issues.json':
              '[{"number": 7, "title": "x", "assignees": [], "labels": []}]',
        },
      );
      expect(r.assignCalls, isEmpty);
      expect(r.exitCode, 0);
    });

    test('--reason triage-label assigns iff triage:confirmed present', () {
      final r1 = runGate(
[        '7', '--reason', 'triage-label'],
        fixtures: {
          'issues.json':
              '[{"number": 7, "title": "x", "assignees": [], '
              '"labels": [{"name": "triage:confirmed"}]}]',
        },
      );
      expect(r1.assignCalls, hasLength(1));
      final r2 = runGate(
[        '8', '--reason', 'triage-label'],
        fixtures: {
          'issues.json':
              '[{"number": 8, "title": "y", "assignees": [], "labels": []}]',
        },
      );
      expect(r2.assignCalls, isEmpty);
    });
  });

  // ── T5–T8 — static filing contract across every auto-filer ─────────────
  group('T5–T8 — static filing contract across auto-filers', () {
    final filers = <String, List<String>>{
      'scripts/daily_publish_report.sh': ['.sh'],
      'scripts/sweep_stale_drafts.sh': ['.sh'],
      '.github/workflows/ci.yml': ['.yml'],
      '.github/workflows/coverage-gardener.yml': ['.yml'],
      '.github/workflows/nightly.yml': ['.yml'],
    };

    test('no auto-filer passes --assignee on a gh issue create', () {
      for (final path in filers.keys) {
        final lines = File(path).readAsLinesSync();
        final offenders = <String>[];
        for (var i = 0; i < lines.length; i++) {
          final l = lines[i];
          if (l.contains('issue create') && l.contains('--assignee')) {
            offenders.add('$path:${i + 1}: ${l.trim()}');
          }
        }
        expect(
          offenders,
          isEmpty,
          reason:
              'gh-3223: auto-filers create issues UNASSIGNED — '
              '${offenders.join('\n')}',
        );
      }
    });

    test('every auto-filer routes assignment through the confirmation gate',
        () {
      for (final path in filers.keys) {
        expect(
          File(path).readAsStringSync(),
          contains('issue_assign_if_confirmed.sh'),
          reason: '$path must assign via scripts/issue_assign_if_confirmed.sh',
        );
      }
    });

    test('the gate script exists, is executable, and documents the contract',
        () {
      final script = File('scripts/issue_assign_if_confirmed.sh');
      expect(script.existsSync(), isTrue, reason: 'gate script must exist');
      final mode = FileStat.statSync(script.path).mode;
      expect(
        (mode & 0x49) != 0, // 0o111 — any execute bit
        isTrue,
        reason: 'gate script must be executable',
      );
      final body = script.readAsStringSync();
      for (final needle in [
        '--reason',
        '--signature',
        '--cancelled',
        'triage:confirmed',
        'needs-triage',
      ]) {
        expect(body, contains(needle), reason: 'missing: $needle');
      }
      expect(
        Process.runSync('bash', ['-n', script.path]).exitCode,
        0,
        reason: 'gate script must be valid bash',
      );
    });
  });
}
