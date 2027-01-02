// gh-1478 — daily-publish self-filer: signal-first failure excerpts,
// cancelled-run digests, root-cause dedup (2026-10-10 morning incidents:
// #1472 cancelled leg filed an empty shrug, #1473 quoted the pub.dev
// file-tree listing while the real server message sat one screen above,
// and #1473 re-filed a root cause already open as #1452).
//
// Behavioral coverage in the release_flow_race_test.dart style: stubbed
// `gh` on PATH answering run-view/search/issue calls from per-test fixture
// files (the stub fails loudly on unknown commands so script drift turns
// red), then scripts/daily_publish_report.sh run end-to-end with the LEG_*
// env wiring the daily-publish.yml report job sets.
import 'dart:io';

import 'package:test/test.dart';

final _fixtureRoot = Directory.systemTemp.createTempSync('daily-report-');

/// One stubbed-gh sandbox: `bin/gh` answers from `$GH_STUB_DIR` fixtures
/// and logs every invocation to `$GH_LOG_FILE`.
class ReportRun {
  ReportRun(
    this.exitCode,
    this.output,
    this.summary,
    this.ghLog,
    this.createdBody,
    this.comments,
    this.dir,
  );

  final int exitCode;
  final String output; // stdout+stderr of the report script
  final String summary; // GITHUB_STEP_SUMMARY content
  final List<String> ghLog; // every stubbed gh invocation
  final String createdBody; // body of the created issue ('' = none created)
  final String comments; // concatenated comment bodies per issue
  final String dir; // fixture dir (debugging)

  bool get created => createdBody.isNotEmpty;
  bool get commented => comments.isNotEmpty;
}

/// Fixture logs: the pub.dev publish step's log whose TAIL is a file-tree
/// listing while the real failure (`Message from server`) sits well above
/// the 50-line tail window (the #1473 shape).
const _treeNoiseLog = '''
Publishing flutter_agent_harness 0.1.497 to https://pub.dev:
├── analysis_options.yaml (412 bytes)
├── CHANGELOG.md (262300 bytes)
├── LICENSE (1077 bytes)
├── README.md (11804 bytes)
├── pubspec.yaml (3891 bytes)
├── bin/fah.dart (3122 bytes)
├── lib/flutter_agent_harness.dart (2411 bytes)
├── lib/src/agent/agent_loop.dart (8291 bytes)
├── lib/src/agent/tool_pairing.dart (4102 bytes)
├── lib/src/cli/agent_cli.dart (9122 bytes)
├── lib/src/compaction/auto_compactor.dart (5211 bytes)
├── lib/src/hashline/hashline_patcher.dart (3111 bytes)
├── lib/src/messaging/messaging.dart (4111 bytes)
├── lib/src/redact/redaction_pipeline.dart (6111 bytes)
├── lib/src/session/session.dart (7111 bytes)
├── lib/src/skills/skills.dart (5111 bytes)
├── lib/src/tools/builtin_tools.dart (8111 bytes)
├── lib/src/trajectory/trajectory.dart (4111 bytes)
├── test/agent_loop_test.dart (5111 bytes)
├── test/tool_pairing_test.dart (4111 bytes)
├── test/hashline_test.dart (3111 bytes)
├── test/messaging_test.dart (4111 bytes)
├── test/redaction_test.dart (3111 bytes)
├── test/session_test.dart (4111 bytes)
├── test/skills_test.dart (3111 bytes)
├── test/trajectory_test.dart (3111 bytes)
Uploading...
Message from server: CHANGELOG.md exceeds the maximum content length (262144 bytes)
├── example/main.dart (2111 bytes)
├── docs/ci.md (3111 bytes)
├── docs/hep.md (2111 bytes)
├── site/index.html (4111 bytes)
├── blog/day1.md (1111 bytes)
├── flutter_app/pubspec.yaml (2111 bytes)
├── flutter_app/lib/main.dart (3111 bytes)
├── office_addin/manifest.xml (2111 bytes)
├── browser_ext/manifest.json (1111 bytes)
├── schema/config.schema.json (2111 bytes)
├── prompts/cli/finalize_gate.md (2111 bytes)
├── scripts/daily_publish_report.sh (8111 bytes)
├── scripts/daily_plan.sh (3111 bytes)
├── .github/workflows/daily-publish.yml (4111 bytes)
└── z_last_tree_noise.dart (42 bytes)
''';

/// The inject_failure shape: a failed leg job (no child run) whose per-job
/// log carries the injected ::error:: annotation line.
const _injectedFailureLog = '''
Leg: pub.dev	Checkout	2026-10-10T05:17:10.0000000Z Syncing repository: IstiN/flutter_agent_harness
Leg: pub.dev	Inject failure (test)	2026-10-10T05:17:12.0000000Z ::error::injected failure (inject_failure=pubdev) — exercising the self-filing issue path, nothing published
Leg: pub.dev	Inject failure (test)	2026-10-10T05:17:12.0000000Z ##[error]Process completed with exit code 1.
''';

/// Plain progress noise — no signal line at all (tail-fallback shape).
final _noSignalLog = List<String>.generate(
  80,
  (i) => 'progress line ${i + 1}: checking repository state',
).join('\n');

/// Minimal daily-publish.yml shape for the timeout-ceiling lookup.
const _workflowYaml = '''
name: Daily auto-publish
on:
  schedule:
    - cron: '17 5 * * *'
jobs:
  plan:
    name: Plan (change detection + versions)
    runs-on: ubuntu-latest
    timeout-minutes: 10
  testflight:
    name: 'Leg: TestFlight'
    runs-on: ubuntu-latest
    timeout-minutes: 360
  play:
    name: 'Leg: Play (Android external beta)'
    runs-on: ubuntu-latest
    timeout-minutes: 240
  pubdev:
    name: 'Leg: pub.dev'
    runs-on: ubuntu-latest
    timeout-minutes: 60
  cli:
    name: 'Leg: CLI + macOS desktop'
    runs-on: ubuntu-latest
    timeout-minutes: 360
  website:
    name: 'Leg: Website'
    runs-on: ubuntu-latest
    timeout-minutes: 180
  addin:
    name: 'Leg: Outlook add-in'
    runs-on: ubuntu-latest
    timeout-minutes: 150
''';

/// jobs-API fixture for the daily run 555 (own-run paths: cancelled digest,
/// per-job log resolution).
const _run555Jobs = '''
{
  "jobs": [
    {"databaseId": 1, "name": "Plan (change detection + versions)", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T05:18:00Z"},
    {"databaseId": 11, "name": "Leg: TestFlight", "conclusion": "cancelled", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T11:16:53Z"},
    {"databaseId": 12, "name": "Leg: Play (Android external beta)", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T06:00:00Z"},
    {"databaseId": 22, "name": "Leg: pub.dev", "conclusion": "failure", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T05:18:00Z"},
    {"databaseId": 13, "name": "Leg: CLI + macOS desktop", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T10:00:00Z"},
    {"databaseId": 14, "name": "Leg: Website", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T05:45:00Z"},
    {"databaseId": 15, "name": "Leg: Outlook add-in", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T05:40:00Z"}
  ]
}
''';

/// Same run shape, but the CLI leg job is the cancelled one — exercises the
/// `+` in `Leg: CLI + macOS desktop` against the workflow-yaml ceiling
/// lookup (the fragment must match literally, not as an awk regex).
const _run555JobsCliCancelled = '''
{
  "jobs": [
    {"databaseId": 1, "name": "Plan (change detection + versions)", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T05:18:00Z"},
    {"databaseId": 11, "name": "Leg: TestFlight", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T06:00:00Z"},
    {"databaseId": 12, "name": "Leg: Play (Android external beta)", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T06:00:00Z"},
    {"databaseId": 22, "name": "Leg: pub.dev", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T05:18:00Z"},
    {"databaseId": 13, "name": "Leg: CLI + macOS desktop", "conclusion": "cancelled", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T11:16:53Z"},
    {"databaseId": 14, "name": "Leg: Website", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T05:45:00Z"},
    {"databaseId": 15, "name": "Leg: Outlook add-in", "conclusion": "success", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T05:40:00Z"}
  ]
}
''';

/// BSD `date` stand-in (gh-1649): macOS/BSD `date` has no GNU `-d` —
/// `date -u -d <iso> +%s` fails loud there. Emulates the BSD
/// `date -u -j -f <fmt> <input> +<out>` form for the ISO-UTC shape the
/// jobs API serves (days-from-civil arithmetic, verified byte-equal to
/// GNU date), delegates everything else to the real date (PATH minus the
/// shim dir).
const _bsdDateShim = r'''
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "-d" ]; then
    echo "date: illegal option -- d" >&2
    exit 1
  fi
done
if [ "${1:-}" = "-u" ] && [ "${2:-}" = "-j" ] && [ "${3:-}" = "-f" ] \
   && [ "$4" = '%Y-%m-%dT%H:%M:%SZ' ]; then
  IFS='-T:' read -r y mo d h mi s <<< "$5"
  s="${s%%[!0-9]*}"
  yy=$(( 10#$y )); mm=$(( 10#$mo )); dd=$(( 10#$d ))
  if [ "$mm" -le 2 ]; then yy=$((yy - 1)); fi
  era=$(( (yy >= 0 ? yy : yy - 399) / 400 ))
  yoe=$((yy - era * 400))
  doy=$(( (153 * (mm + (mm > 2 ? -3 : 9)) + 2) / 5 + dd - 1 ))
  doe=$(( yoe * 365 + yoe / 4 - yoe / 100 + doy ))
  days=$(( era * 146097 + doe - 719468 ))
  echo $(( days * 86400 + 10#$h * 3600 + 10#$mi * 60 + 10#$s ))
  exit 0
fi
exec "$(PATH="${PATH#*:}" command -v date)" "$@"
''';

void _installStub(String bin) {
  File('$bin/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
# gh-1478 fixture stub. Serves $GH_STUB_DIR fixtures:
#   run view <id> --json jobs [--jq F]   -> run-<id>.json (jq applied)
#   run view <id> --log[-failed]         -> failed-log-<id>.txt (empty when absent)
#   run view --job <id> --log            -> failed-log-job-<id>.txt (empty when absent)
#   search issues <q> --jq F             -> search.json (loud error when absent)
#   issue list --json .. [--jq F]        -> issues.json (absent = no open issues)
#   issue create --body-file F           -> body copied to created.md, URL echoed
#   issue comment <n> --body-file F      -> body appended to comments.md
# Every invocation is logged to $GH_LOG_FILE; unknown commands fail loudly.
echo "$*" >> "$GH_LOG_FILE"
cmd="$1"; shift || true
case "$cmd" in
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
      if [ -n "$job" ]; then
        f="$GH_STUB_DIR/failed-log-job-$job.txt"
      else
        f="$GH_STUB_DIR/failed-log-$id.txt"
      fi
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
        jqf="."; argn=""; argv=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --jq) jqf="$2"; shift 2 ;;
            # gh-2359: the run-id join query passes --arg run_url —
            # forwarded to the real jq so the filter can reference it.
            --arg) argn="$2"; argv="$3"; shift 3 ;;
            --repo|--state|--label|--limit) shift 2 ;;
            --json) shift 2 ;;
            *) shift ;;
          esac
        done
        f="$GH_STUB_DIR/issues.json"
        if [ -f "$f" ]; then
          if [ -n "$argn" ]; then jq -r --arg "$argn" "$argv" "$jqf" "$f"; else jq -r "$jqf" "$f"; fi
        else echo '[]' | jq -r "$jqf"; fi
        ;;
      create)
        body=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --body-file) body="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        [ -n "$body" ] && [ -f "$body" ] && cp "$body" "$GH_STUB_DIR/created.md"
        echo "https://github.com/OWNER/REPO/issues/99"
        ;;
      comment)
        num="$1"; shift || true
        body=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --body-file) body="$2"; shift 2 ;;
            # gh-2359: the run-id cross-link comments inline (--body) —
            # capture both shapes so assertions read comments.md.
            --body) body="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        if [ -n "$body" ]; then
          {
            echo "── comment on #$num ──"
            if [ -f "$body" ]; then cat "$body"; else printf '%s\n' "$body"; fi
          } >> "$GH_STUB_DIR/comments.md"
        fi
        ;;
      close)
        : # logged by the stub preamble; nothing to serve
        ;;
      *) echo "stub: unexpected gh invocation: issue $sub $*" >&2; exit 1 ;;
    esac
    ;;
  label) exit 0 ;;
  *) echo "stub: unexpected gh invocation: $cmd $*" >&2; exit 1 ;;
esac
''');
  Process.runSync('chmod', ['+x', '$bin/gh']);
}

/// Runs scripts/daily_publish_report.sh with [legResults] (e.g.
/// `{'pubdev': 'failure'}`), [legUrls] (child run links) and [fixtures]
/// (extra $GH_STUB_DIR files: failed logs, run-555.json, search.json,
/// issues.json, ...). All legs default to `skipped`; the pubdev success
/// override defaults to up-to-date.
ReportRun runReport(
  String name, {
  Map<String, String> legResults = const {},
  Map<String, String> legUrls = const {},
  Map<String, String> fixtures = const {},
  bool withWorkflowYaml = false,
  String pubdevStatusOverride = 'up-to-date',

  /// needs.plan.result — 'success' by default; 'cancelled'/'failure' drive
  /// the report's plan-branch paths.
  String planResult = 'success',

  /// OS-tool stand-ins (name -> script body) installed in a PATH-prepended
  /// dir — reproduces host differences (e.g. BSD `date`/`sed` on macOS dev
  /// hosts, gh-1649) without requiring that host.
  Map<String, String> pathShims = const {},
}) {
  final dir =
      '${_fixtureRoot.path}/$name-${DateTime.now().microsecondsSinceEpoch}';
  Directory('$dir/bin').createSync(recursive: true);
  _installStub('$dir/bin');
  var pathPrefix = '$dir/bin';
  if (pathShims.isNotEmpty) {
    Directory('$dir/shims').createSync();
    pathShims.forEach((name, body) {
      File('$dir/shims/$name').writeAsStringSync(body);
      Process.runSync('chmod', ['+x', '$dir/shims/$name']);
    });
    pathPrefix = '$dir/shims:$pathPrefix';
  }
  if (withWorkflowYaml) {
    File('$dir/daily-publish.yml').writeAsStringSync(_workflowYaml);
  }
  fixtures.forEach((k, v) => File('$dir/$k').writeAsStringSync(v));

  final env = <String, String>{
    'PATH': '$pathPrefix:${Platform.environment['PATH']}',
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
    if (withWorkflowYaml) 'DAILY_PUBLISH_WORKFLOW': '$dir/daily-publish.yml',
  };

  final res = Process.runSync(
    'bash',
    [File('scripts/daily_publish_report.sh').absolute.path],
    workingDirectory: dir,
    environment: env,
  );
  return ReportRun(
    res.exitCode,
    '${res.stdout}${res.stderr}',
    File('$dir/summary.md').existsSync()
        ? File('$dir/summary.md').readAsStringSync()
        : '',
    File('$dir/gh.log').existsSync()
        ? File('$dir/gh.log').readAsLinesSync()
        : <String>[],
    File('$dir/created.md').existsSync()
        ? File('$dir/created.md').readAsStringSync()
        : '',
    File('$dir/comments.md').existsSync()
        ? File('$dir/comments.md').readAsStringSync()
        : '',
    dir,
  );
}

void main() {
  // ── AC1 — signal-first excerpt over tree noise (#1473) ──────────────────
  group('signal-first excerpt', () {
    test(
      'tree-noise child log -> quotes the server message, not the tree tail',
      () {
        final r = runReport(
          'tree-noise',
          legResults: const {'pubdev': 'failure'},
          legUrls: const {
            'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
          },
          fixtures: const {'failed-log-777.txt': _treeNoiseLog},
        );
        expect(r.exitCode, isNot(0), reason: r.output);
        expect(
          r.created,
          isTrue,
          reason: 'a failing leg files an issue: ${r.output}',
        );
        expect(
          r.createdBody,
          contains(
            'Message from server: CHANGELOG.md exceeds the maximum '
            'content length (262144 bytes)',
          ),
          reason: 'the signal line must be quoted, not the tree tail',
        );
        expect(
          r.createdBody,
          isNot(contains('z_last_tree_noise.dart')),
          reason: 'the raw tail is tree noise and must not dominate the digest',
        );
        // The normalized signature is embedded for future root-cause dedup.
        expect(
          r.createdBody,
          contains(
            'daily-publish-sig: CHANGELOG.md exceeds the maximum content '
            'length (262144 bytes)',
          ),
          reason: 'the server message is the root-cause signature',
        );
      },
    );

    test('priority order: ::error:: beats a later Message from server', () {
      final log = '''
first noise line
plain progress
Message from server: some secondary complaint
more noise
::error::primary injected failure (inject_failure=play) — nothing dispatched
final noise line
''';
      final r = runReport(
        'priority',
        legResults: const {'play': 'failure'},
        legUrls: const {
          'play': 'https://github.com/OWNER/REPO/actions/runs/888',
        },
        fixtures: {'failed-log-888.txt': log},
      );
      expect(r.created, isTrue, reason: r.output);
      // The signature comes from the highest-priority signal (::error::)...
      expect(
        r.createdBody,
        contains('daily-publish-sig: primary injected failure'),
      );
      expect(
        r.createdBody,
        isNot(contains('daily-publish-sig: Message from server')),
      );
      // ...while the excerpt still quotes the first matches with context.
      expect(
        r.createdBody,
        contains('Message from server: some secondary complaint'),
      );
      expect(r.createdBody, contains('::error::primary injected failure'));
    });

    test('no signal line at all -> raw tail fallback', () {
      final r = runReport(
        'tail-fallback',
        legResults: const {'website': 'failure'},
        legUrls: const {
          'website': 'https://github.com/OWNER/REPO/actions/runs/889',
        },
        fixtures: {'failed-log-889.txt': _noSignalLog},
      );
      expect(r.created, isTrue, reason: r.output);
      expect(
        r.createdBody,
        contains('progress line 80'),
        reason: 'without a signal line the excerpt is the raw tail',
      );
      expect(
        r.createdBody,
        isNot(contains('progress line 10')),
        reason: 'the fallback tail is bounded',
      );
      expect(
        r.createdBody,
        isNot(contains('Error signature')),
        reason: 'no signature is derived from noise',
      );
      expect(
        r.ghLog.where((l) => l.contains('search issues')),
        isEmpty,
        reason: 'no signature -> no root-cause search',
      );
    });
  });

  // ── AC2 — cancelled-run digest: job + timeout ceiling + elapsed (#1472) ─
  group('cancelled-run digest', () {
    test('cancelled leg -> dedicated section with job, ceiling, elapsed', () {
      final r = runReport(
        'cancelled-leg',
        legResults: const {'testflight': 'cancelled'},
        fixtures: const {
          'run-555.json': _run555Jobs,
          'failed-log-job-11.txt': 'checkout noise\nmid-checkout kill point',
        },
        withWorkflowYaml: true,
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(r.created, isTrue, reason: r.output);
      // Which job was in flight, its timeout-minutes, elapsed-vs-ceiling —
      // the #1472 empty-shrug class must be gone.
      expect(r.createdBody, contains('Cancelled while running'));
      expect(r.createdBody, contains('Leg: TestFlight'));
      expect(
        r.createdBody,
        contains('5h59m53s'),
        reason: '05:17:00Z -> 11:16:53Z elapsed',
      );
      expect(
        r.createdBody,
        contains('360'),
        reason: 'the timeout-minutes ceiling from daily-publish.yml',
      );
      expect(
        r.createdBody,
        isNot(contains('(no failed-step log available')),
        reason: 'the cancelled leg job log IS served per-job mid-run',
      );
      expect(r.createdBody, contains('mid-checkout kill point'));
      expect(r.summary, contains('⚠️'));
    });

    test(
      'cancelled digest still extracts elapsed on BSD hosts (no GNU date -d)',
      () {
        // gh-1649: `date -u -d <iso> +%s` is GNU-only — on macOS dev hosts
        // (where the pre-commit hook runs) both timestamps resolved empty and
        // the digest degraded to "killed after unknown elapsed". Shim `date`
        // to BSD behavior and demand the real elapsed (the portable pair
        // release_dedupe_check.sh already uses: GNU -d, then BSD -j -f).
        final r = runReport(
          'cancelled-bsd-date',
          legResults: const {'testflight': 'cancelled'},
          fixtures: const {
            'run-555.json': _run555Jobs,
            'failed-log-job-11.txt': 'checkout noise\nmid-checkout kill point',
          },
          withWorkflowYaml: true,
          pathShims: const {'date': _bsdDateShim},
        );
        expect(
          r.createdBody,
          contains('5h59m53s'),
          reason:
              '05:17:00Z -> 11:16:53Z elapsed, BSD date included:\n'
              '${r.createdBody}',
        );
        expect(
          r.createdBody,
          isNot(contains('unknown elapsed')),
          reason: r.createdBody,
        );
      },
    );

    test('ceiling lookup handles the CLI leg name with a literal +', () {
      final r = runReport(
        'cancelled-cli',
        legResults: const {'cli': 'cancelled'},
        fixtures: const {'run-555.json': _run555JobsCliCancelled},
        withWorkflowYaml: true,
      );
      expect(r.created, isTrue, reason: r.output);
      expect(
        r.createdBody,
        contains('Leg: CLI + macOS desktop'),
        reason: 'the cancelled CLI leg job is resolved from the jobs API',
      );
      expect(
        r.createdBody,
        contains('Timeout ceiling'),
        reason: 'the CLI leg name contains + which must match literally',
      );
      expect(
        r.createdBody,
        contains('360'),
        reason: 'the fixture yaml gives the CLI leg timeout-minutes: 360',
      );
    });

    test('cancelled digest degrades gracefully without the workflow file', () {
      final r = runReport(
        'cancelled-no-yaml',
        legResults: const {'testflight': 'cancelled'},
        fixtures: const {'run-555.json': _run555Jobs},
      );
      expect(r.created, isTrue, reason: r.output);
      expect(r.createdBody, contains('Leg: TestFlight'));
      expect(r.createdBody, contains('5h59m53s'));
      // No ceiling known -> say so, never invent one.
      expect(r.createdBody, isNot(contains('timeout ceiling')));
    });
  });

  // ── gh-3210 — whole-run cancellation must not fan out per-leg issues ────
  // Daily run 53260765343 (2027-01-02): the owner dispatched the daily
  // manually and cancelled the whole run ~15s later, before any leg ran a
  // step. GitHub marked the plan job AND every leg job `cancelled` at the
  // same instant, and the report filed five separate "[daily-publish] <leg>
  // leg failed" issues (plan 3209, play 3210, cli 3212, website 3213, addin
  // 3215) from ONE operator action. A whole-run kill is not leg evidence:
  // the per-leg `cancelled` verdicts are spillover, the child runs were
  // never judged, and the next daily run re-dispatches and judges fresh.
  //
  /// The gh-3210 shape: plan cancelled mid-checkout + every leg cancelled
  /// together within seconds, zero steps run anywhere (real job names and
  /// timestamps from run 53260765343).
  const run555WholeRunCancelledJobs = '''
{
  "jobs": [
    {"databaseId": 1, "name": "Plan (change detection + versions)", "conclusion": "cancelled", "startedAt": "2027-01-02T06:33:48Z", "completedAt": "2027-01-02T06:33:58Z"},
    {"databaseId": 11, "name": "Leg: TestFlight", "conclusion": "cancelled", "startedAt": "2027-01-02T06:33:58Z", "completedAt": "2027-01-02T06:33:58Z"},
    {"databaseId": 12, "name": "Leg: Play (Android external beta)", "conclusion": "cancelled", "startedAt": "2027-01-02T06:33:59Z", "completedAt": "2027-01-02T06:33:59Z"},
    {"databaseId": 22, "name": "Leg: pub.dev", "conclusion": "cancelled", "startedAt": "2027-01-02T06:33:59Z", "completedAt": "2027-01-02T06:33:59Z"},
    {"databaseId": 13, "name": "Leg: CLI + macOS desktop", "conclusion": "cancelled", "startedAt": "2027-01-02T06:33:59Z", "completedAt": "2027-01-02T06:33:59Z"},
    {"databaseId": 14, "name": "Leg: Website", "conclusion": "cancelled", "startedAt": "2027-01-02T06:33:58Z", "completedAt": "2027-01-02T06:33:58Z"},
    {"databaseId": 15, "name": "Leg: Outlook add-in", "conclusion": "cancelled", "startedAt": "2027-01-02T06:33:58Z", "completedAt": "2027-01-02T06:33:58Z"}
  ]
}
''';

  group('whole-run cancellation (gh-3210)', () {
    test(
      'a whole-run kill files NO per-leg issues and stays green-neutral',
      () {
        final r = runReport(
          'whole-run-cancel',
          planResult: 'cancelled',
          legResults: const {
            'testflight': 'cancelled',
            'play': 'cancelled',
            'pubdev': 'cancelled',
            'cli': 'cancelled',
            'website': 'cancelled',
            'addin': 'cancelled',
          },
          fixtures: const {'run-555.json': run555WholeRunCancelledJobs},
          withWorkflowYaml: true,
        );
        expect(
          r.created,
          isFalse,
          reason:
              'one operator cancellation must not file five "leg failed" '
              'issues (gh-3209/3210/3212/3213/3215):\n${r.output}',
        );
        expect(
          r.ghLog.where((l) => l.contains('issue create')),
          isEmpty,
          reason: r.ghLog.join('\n'),
        );
        expect(r.comments, isEmpty, reason: r.comments);
        // The report job goes green-neutral: the run itself already carries
        // the cancelled verdict; failing the report would just re-state it.
        expect(r.exitCode, 0, reason: r.output);
        expect(r.summary, contains('whole run'));
        // The table rows still show the cancelled verdict — visibly, but as
        // spillover, not as leg failures.
        expect(r.summary, contains('⚠️'));
      },
    );

    test('a whole-run kill never closes a leg issue either', () {
      // A cancelled verdict is not a green verdict: an open issue for a
      // leg from an earlier run stays open.
      final r = runReport(
        'whole-run-cancel-no-close',
        planResult: 'cancelled',
        legResults: const {'testflight': 'cancelled', 'play': 'cancelled'},
        fixtures: const {
          'run-555.json': run555WholeRunCancelledJobs,
          'issues.json':
              '[{"number": 3194, "title": "[daily-publish] testflight leg failed", "body": "x"}]',
        },
        withWorkflowYaml: true,
      );
      expect(
        r.ghLog.where((l) => l.contains('issue close')),
        isEmpty,
        reason: r.ghLog.join('\n'),
      );
      expect(r.exitCode, 0, reason: r.output);
    });

    test('mixed shape: a genuinely failed leg still files; cancelled '
        'siblings do not', () {
      // One leg carries a real failure verdict while the whole-run kill
      // cancelled the rest — the failure files (unchanged), the cancelled
      // legs stay silent.
      final r = runReport(
        'whole-run-mixed',
        planResult: 'cancelled',
        legResults: const {
          'pubdev': 'failure',
          'play': 'cancelled',
          'website': 'cancelled',
        },
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
        },
        fixtures: const {
          'run-555.json': run555WholeRunCancelledJobs,
          'failed-log-777.txt': _injectedFailureLog,
          'search.json': '[]',
        },
        withWorkflowYaml: true,
      );
      expect(
        r.ghLog.where((l) => l.contains('issue create')),
        hasLength(1),
        reason:
            'only the pubdev failure files; the cancelled play/website legs '
            'must not file:\n${r.ghLog.join('\n')}',
      );
      expect(r.created, isTrue, reason: r.output);
      expect(
        r.createdBody,
        contains('**Leg:** `pubdev`'),
        reason: 'the pubdev failure digest — the only real verdict',
      );
      expect(r.exitCode, isNot(0), reason: 'the pubdev failure reddens');
      expect(r.summary, contains('whole run'));
    });

    test('boundary: exactly two cancelled jobs (plan + one leg) already '
        'classify as a whole-run kill', () {
      // n=2 is the detector's threshold — the smallest shape that proves
      // the kill hit the RUN, not one leg. The leg never ran (cancelled
      // alongside plan), so there is no leg evidence to file. The fixture
      // carries exactly two `cancelled` jobs; the rest finished green
      // before the kill.
      final twoCanceledJobs = '''
{
  "jobs": [
    {"databaseId": 1, "name": "Plan (change detection + versions)", "conclusion": "cancelled", "startedAt": "2027-01-02T06:33:48Z", "completedAt": "2027-01-02T06:33:58Z"},
    {"databaseId": 11, "name": "Leg: TestFlight", "conclusion": "success", "startedAt": "2027-01-02T06:33:58Z", "completedAt": "2027-01-02T06:34:00Z"},
    {"databaseId": 12, "name": "Leg: Play (Android external beta)", "conclusion": "cancelled", "startedAt": "2027-01-02T06:33:59Z", "completedAt": "2027-01-02T06:33:59Z"},
    {"databaseId": 22, "name": "Leg: pub.dev", "conclusion": "success", "startedAt": "2027-01-02T06:33:59Z", "completedAt": "2027-01-02T06:34:01Z"},
    {"databaseId": 13, "name": "Leg: CLI + macOS desktop", "conclusion": "success", "startedAt": "2027-01-02T06:33:59Z", "completedAt": "2027-01-02T06:34:01Z"},
    {"databaseId": 14, "name": "Leg: Website", "conclusion": "success", "startedAt": "2027-01-02T06:33:58Z", "completedAt": "2027-01-02T06:34:00Z"},
    {"databaseId": 15, "name": "Leg: Outlook add-in", "conclusion": "success", "startedAt": "2027-01-02T06:33:58Z", "completedAt": "2027-01-02T06:34:00Z"}
  ]
}
''';
      final r = runReport(
        'whole-run-boundary-2',
        planResult: 'cancelled',
        legResults: const {'play': 'cancelled'},
        fixtures: {'run-555.json': twoCanceledJobs},
        withWorkflowYaml: true,
      );
      expect(
        r.ghLog.where((l) => l.contains('issue create')),
        isEmpty,
        reason: r.ghLog.join('\n'),
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.summary, contains('whole run'));
    });

    test('two legs hit their OWN ceilings in one run — both digests file '
        '(NOT a whole-run kill)', () {
      // Rework-review blind spot of a raw ">=2 cancelled jobs" count: a
      // shared external outage (App Store Connect, GitHub API, pub.dev)
      // can hang TWO watchers past their own timeout-minutes in the SAME
      // run. Both jobs are genuine self-timeouts — killed AT their
      // ceiling, like the gh-1478 single-leg shape — so the detector must
      // not classify them as a whole-run kill: both digests file and the
      // report reddens. Predicted RED on the pre-fix detector: the raw
      // n>=2 count misreads this shape as a whole-run kill, files 0
      // issues and exits 0 — silently suppressing both digests.
      final twoOwnCeilingTimeouts = '''
{
  "jobs": [
    {"databaseId": 1, "name": "Plan (change detection + versions)", "conclusion": "success", "startedAt": "2027-01-02T06:33:48Z", "completedAt": "2027-01-02T06:34:30Z"},
    {"databaseId": 11, "name": "Leg: TestFlight", "conclusion": "cancelled", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T11:16:53Z"},
    {"databaseId": 12, "name": "Leg: Play (Android external beta)", "conclusion": "success", "startedAt": "2027-01-02T06:33:59Z", "completedAt": "2027-01-02T07:33:59Z"},
    {"databaseId": 22, "name": "Leg: pub.dev", "conclusion": "success", "startedAt": "2027-01-02T06:33:59Z", "completedAt": "2027-01-02T06:40:00Z"},
    {"databaseId": 13, "name": "Leg: CLI + macOS desktop", "conclusion": "cancelled", "startedAt": "2026-10-10T05:17:00Z", "completedAt": "2026-10-10T11:16:53Z"},
    {"databaseId": 14, "name": "Leg: Website", "conclusion": "success", "startedAt": "2027-01-02T06:33:58Z", "completedAt": "2027-01-02T06:50:00Z"},
    {"databaseId": 15, "name": "Leg: Outlook add-in", "conclusion": "success", "startedAt": "2027-01-02T06:33:58Z", "completedAt": "2027-01-02T06:45:00Z"}
  ]
}
''';
      final r = runReport(
        'whole-run-two-own-ceiling-timeouts',
        legResults: const {'testflight': 'cancelled', 'cli': 'cancelled'},
        fixtures: {'run-555.json': twoOwnCeilingTimeouts},
        withWorkflowYaml: true,
      );
      expect(
        r.ghLog.where((l) => l.contains('issue create')),
        hasLength(2),
        reason:
            'testflight and cli are both at their own 360m ceilings '
            '(5h59m53s elapsed) — genuine leg-timeout digests, not '
            'spillover of one kill:\n${r.ghLog.join('\n')}',
      );
      expect(
        r.createdBody,
        contains('Cancelled while running'),
        reason: r.createdBody,
      );
      expect(r.exitCode, isNot(0), reason: 'cancelled legs redden');
      expect(
        r.summary,
        isNot(contains('whole run')),
        reason:
            'at-ceiling cancellations are leg timeouts, not a whole-run '
            'kill:\n${r.summary}',
      );
    });
  });

  // ── AC3 — root-cause dedup by normalized signature (#1473 vs #1452) ─────
  group('root-cause dedup', () {
    test(
      'open issue carrying the same signature -> comment, not a new issue',
      () {
        final r = runReport(
          'sig-dedup',
          legResults: const {'pubdev': 'failure'},
          legUrls: const {
            'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
          },
          fixtures: const {
            'failed-log-777.txt': _treeNoiseLog,
            // #1452: the CHANGELOG > 256 KiB root cause is already open.
            'search.json': '[{"number": 1452}]',
          },
        );
        expect(r.exitCode, isNot(0), reason: r.output);
        expect(
          r.created,
          isFalse,
          reason: 'a signature match must not file a symptom duplicate',
        );
        expect(
          r.ghLog.where((l) => l.contains('issue comment 1452')),
          hasLength(1),
          reason: 'the digest lands as a comment on the root-cause issue',
        );
        expect(r.comments, contains('Root-cause dedup'));
        expect(r.comments, contains('#1452'));
        expect(
          r.comments,
          contains(
            'Message from server: CHANGELOG.md exceeds the maximum '
            'content length (262144 bytes)',
          ),
          reason: 'the comment still carries the full digest',
        );
        expect(
          r.comments,
          contains('https://github.com/OWNER/REPO/actions/runs/777'),
          reason: 'the new run link rides the comment',
        );
        expect(
          r.ghLog.singleWhere((l) => l.contains('search issues')),
          contains('CHANGELOG.md exceeds the maximum content length'),
          reason: 'the search query carries the normalized signature',
        );
      },
    );

    test(
      'gh log line 2+ items: two signal lines both quoted in the dedup comment',
      () {
        final log = '''
noise
::error::first recurring failure (inject_failure=cli) — nothing dispatched
padding
padding
padding
error: second recurring failure: compiler exploded
tail noise
''';
        final r = runReport(
          'sig-dedup-multi',
          legResults: const {'cli': 'failure'},
          legUrls: const {
            'cli': 'https://github.com/OWNER/REPO/actions/runs/890',
          },
          fixtures: {
            'failed-log-890.txt': log,
            'search.json': '[{"number": 1400}]',
          },
        );
        expect(r.created, isFalse);
        expect(r.comments, contains('first recurring failure'));
        expect(
          r.comments,
          contains('second recurring failure: compiler exploded'),
          reason: 'every signal match in the window is quoted, not just one',
        );
      },
    );
  });

  // ── gh-2359 AC3 — same-run cross-link at file time ───────────────────────
  // 2026-11-20: #2336 (sweep finding) and #2337 (leg failure) were filed
  // from run 44680178688 with different signatures and one shared root;
  // nothing joined them at file time.
  group('same-run cross-link (gh-2359 AC3)', () {
    // An open issue already carrying THIS daily run's URL (the sweep
    // finding #2336, run 555 in fixtures).
    const sameRunSweepIssue =
        '[{"number": 2336, "title": "[daily-publish] stale release drafts swept",'
        ' "body": "**Sweep run:** https://github.com/OWNER/REPO/actions/runs/555\\n\\n**Swept:** 2 stale pipeline-created draft(s)"}]';

    test('a fresh leg failure cross-links the same-run open issue', () {
      final r = runReport(
        'run-link',
        legResults: const {'pubdev': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
        },
        fixtures: const {
          'failed-log-777.txt': _treeNoiseLog,
          'issues.json': sameRunSweepIssue,
        },
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(r.created, isTrue, reason: r.output);
      expect(
        r.comments,
        contains('── comment on #99 ──'),
        reason: 'the cross-link lands on the freshly filed issue',
      );
      expect(
        r.comments,
        contains('same run as #2336 — roots may be shared'),
        reason: 'the AC3 phrase, naming the peer',
      );
      expect(
        r.ghLog.where((l) => l.contains('issue comment 99')),
        hasLength(1),
        reason: 'exactly one cross-link comment',
      );
    });

    test('no same-run open issue -> no cross-link comment', () {
      final r = runReport(
        'run-link-none',
        legResults: const {'pubdev': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
        },
        fixtures: const {
          'failed-log-777.txt': _treeNoiseLog,
          'issues.json':
              '[{"number": 282, "title": "[daily-publish] stale release drafts swept", "body": "old finding from another run"}]',
        },
      );
      expect(r.created, isTrue, reason: r.output);
      expect(r.comments, isEmpty, reason: r.comments);
    });

    test('the run URL is the join key: a different-run issue never links', () {
      final r = runReport(
        'run-link-url-key',
        legResults: const {'pubdev': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
        },
        fixtures: const {
          'failed-log-777.txt': _treeNoiseLog,
          // Same title/label family, but its body carries ANOTHER run's
          // URL (777 is the child run, not this daily run 555).
          'issues.json':
              '[{"number": 2336, "title": "[daily-publish] stale release drafts swept", "body": "**Sweep run:** https://github.com/OWNER/REPO/actions/runs/444"}]',
        },
      );
      expect(r.created, isTrue, reason: r.output);
      expect(r.comments, isEmpty, reason: r.comments);
    });

    test('two failing legs in one run: the second filing cross-links the '
        'first (both carry the same run URL)', () {
      // The first leg's issue is already open (#99 from the create stub's
      // perspective is the NEW one; here the earlier leg's issue pre-exists
      // as #98 carrying the run URL).
      final r = runReport(
        'run-link-two-legs',
        legResults: const {'pubdev': 'failure', 'cli': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
          'cli': 'https://github.com/OWNER/REPO/actions/runs/890',
        },
        fixtures: {
          'failed-log-777.txt': _treeNoiseLog,
          'failed-log-890.txt': '''
Leg: CLI + macOS desktop\tBuild\t2026-10-10T05:20:00.0000000Z ::error::CLI leg failure (second filing of run 555)
''',
          'issues.json':
              '[{"number": 98, "title": "[daily-publish] pub.dev leg failed", "body": "**Daily run:** https://github.com/OWNER/REPO/actions/runs/555"}]',
        },
      );
      expect(r.created, isTrue, reason: r.output);
      expect(
        r.comments,
        contains('same run as #98 — roots may be shared'),
        reason: 'the CLI filing names the pub.dev issue filed from run 555',
      );
    });
  });

  // ── gh-2359 AC4 — REG: signature dedupe is unchanged ────────────────────
  group('signature dedupe REG (gh-2359 AC4)', () {
    test('a same-signature issue in the same run still dedupes: comment on '
        'the open root cause, no new issue, no cross-link noise', () {
      final r = runReport(
        'sig-dedup-reg',
        legResults: const {'pubdev': 'failure'},
        legUrls: const {
          'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
        },
        fixtures: const {
          'failed-log-777.txt': _treeNoiseLog,
          // The root cause is already tracked (#1452)…
          'search.json': '[{"number": 1452}]',
          // …AND a same-run sweep issue is open. The signature path must
          // still win: dedupe by root cause, no new issue, no run-link
          // side effects.
          'issues.json':
              '[{"number": 2336, "title": "[daily-publish] stale release drafts swept", "body": "**Sweep run:** https://github.com/OWNER/REPO/actions/runs/555"}]',
        },
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(
        r.created,
        isFalse,
        reason: 'the signature dedupe must keep suppressing the duplicate',
      );
      expect(
        r.ghLog.where((l) => l.contains('issue comment 1452')),
        hasLength(1),
        reason: 'the digest still lands on the root-cause issue',
      );
      expect(r.comments, contains('Root-cause dedup'));
      expect(
        r.comments,
        isNot(contains('Same-run cross-link')),
        reason: 'no issue was filed, so no cross-link comment fires',
      );
    });
  });

  // ── AC4 — existing lifecycle behavior is unchanged ──────────────────────
  group('existing lifecycle behavior', () {
    test(
      'dedup by open leg issue (title match) still comments, never re-files',
      () {
        final r = runReport(
          'title-dedup',
          legResults: const {'pubdev': 'failure'},
          legUrls: const {
            'pubdev': 'https://github.com/OWNER/REPO/actions/runs/777',
          },
          fixtures: const {
            'failed-log-777.txt': _treeNoiseLog,
            'search.json': '[]',
            'issues.json':
                '[{"number": 1400, "title": "[daily-publish] pubdev leg failed"}]',
          },
        );
        expect(r.exitCode, isNot(0), reason: r.output);
        expect(r.created, isFalse);
        expect(
          r.ghLog.where((l) => l.contains('issue comment 1400')),
          hasLength(1),
        );
      },
    );

    test('auto-close on green still closes the leg issue', () {
      final r = runReport(
        'auto-close',
        legResults: const {'pubdev': 'success'},
        fixtures: const {
          'issues.json':
              '[{"number": 1401, "title": "[daily-publish] pubdev leg failed"}]',
        },
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.created, isFalse);
      expect(
        r.ghLog.where((l) => l.contains('issue close 1401')),
        hasLength(1),
      );
    });

    test('all-skipped stays green and files nothing', () {
      final r = runReport('all-skipped');
      expect(r.exitCode, 0, reason: r.output);
      expect(r.created, isFalse);
      expect(r.commented, isFalse);
      expect(r.summary, contains('No issue lifecycle actions'));
    });
  });

  // ── inject_failure shape: failed leg job, no child run, per-job log ─────
  group('inject_failure end-to-end shape', () {
    test('failed leg job log is resolved per-job and the injected ::error:: '
        'line is quoted + signed', () {
      final r = runReport(
        'inject-shape',
        legResults: const {'pubdev': 'failure'},
        fixtures: const {
          'run-555.json': _run555Jobs,
          'failed-log-job-22.txt': _injectedFailureLog,
        },
      );
      expect(r.created, isTrue, reason: r.output);
      expect(
        r.createdBody,
        contains('injected failure (inject_failure=pubdev)'),
        reason:
            'the filed digest quotes the injected error line verbatim — '
            'this is what the workflow verify step asserts',
      );
      expect(
        r.createdBody,
        contains('daily-publish-sig: injected failure (inject_failure=pubdev)'),
        reason:
            'gh log prefixes (job/step/timestamp) are stripped from the '
            'signature',
      );
    });
  });

  // ── wiring — the workflow asserts the excerpt, the script ships the bits ─
  group('wiring', () {
    test(
      'daily-publish.yml verifies the injected excerpt, not just issue creation',
      () {
        final daily = File(
          '.github/workflows/daily-publish.yml',
        ).readAsStringSync();
        expect(
          daily,
          contains('Verify injected-failure excerpt'),
          reason: 'the TEST hook must assert the digest content (gh-1478)',
        );
        expect(daily, contains('inject_failure verify'));
        expect(daily, contains('injected failure (inject_failure='));
        expect(
          daily,
          contains("inputs.inject_failure != ''"),
          reason:
              'on schedule triggers the inputs context is EMPTY (not '
              "'none'), so the verify step must also gate on != '' or the "
              'daily cron goes red every run hunting a nonexistent issue',
        );
      },
    );

    test('report script ships the gh-1478 machinery', () {
      final script = File('scripts/daily_publish_report.sh').readAsStringSync();
      for (final needle in [
        'signal_excerpt',
        'error_signature',
        'find_issue_by_signature',
        'cancelled_job_info',
        'leg_ceiling_minutes',
        'daily-publish-sig',
        '--log-failed',
        '--job',
        'search issues',
      ]) {
        expect(script, contains(needle), reason: 'missing: $needle');
      }
    });
  });
}
