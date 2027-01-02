// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Issue #2331: `scripts/load_drop_retry.sh` — the bounded loopback-ws
/// load-drop retry behind the sharded dart test legs.
///
/// Under CI-leg load the dart test loader's loopback WebSocket to a freshly
/// spawned test VM dies mid-handshake (`Failed to load "x_test.dart": Connection closed before full header was received` /
/// `Connection reset by peer, uri=http://127.0.0.1:…/ws`). The victim file is arbitrary, never an
/// assertion failure (10/10 occurrences on the card). The wrapper must:
///   - rerun at all ONLY on that signature (no signature → no rerun, loud);
///   - rerun the FULL failed inventory of the failing attempt — the
///     ws-dropped files PLUS every failed suite the attempt's reporter log
///     records (`gate_failed_targets.py`) — so a healed rerun can never
///     mask a co-occurring real failure (PR #2347 review round 1,
///     blocking): assertion failure + drop → the rerun includes the
///     failing suite and the shard stays red;
///   - never rerun blind (signature without any failed-file inventory);
///   - retry with BOUND: each red attempt whose OWN output carries the
///     signature buys one more rerun of that attempt's inventory, up to
///     `$LOAD_DROP_RETRY_MAX_RERUNS` (default 2), with a drain backoff
///     before each rerun (`$LOAD_DROP_RETRY_BACKOFF_S`, default 5 s,
///     doubling per rerun) — detection reads the failing attempt's own
///     console segment, so a healed file's old signature line can never
///     re-arm the loop;
///   - point each rerun's --file-reporter at `<retry-log>.rerunK` while
///     the main log keeps attempt-1 evidence for junit/duration consumers.
/// Fixture-tested here with a stubbed runner — no CI, no real dart test.
///
/// gh-2381 (merged on top of the #2379 bounded loop) extends the same
/// discipline to the engine-abandonment wedge (run 45200064457, PTY shard
/// 2/3): a coverage-gather crash kills the test_core engine mid-queue —
/// tests left IN FLIGHT (tearDowns never run → live pty2 children → the
/// `Attempt:N waiting for isolate _waitForExitCode` exit-handshake wedge,
/// whole 40-minute budget burned, job concluded `cancelled`) and whole
/// suites never loaded (allSuites 26 planned, 16 loaded). The wrapper now
///   - SIGKILLs the wedged runner's process group on sustained
///     `Attempt:N waiting for isolate` spam counted over THIS attempt's
///     fresh console bytes (AC24: a rerun sharing the console is never
///     insta-killed by attempt-1 spam) — never again a 40-minute burn;
///   - treats unfinished tests and never-loaded invocation targets as
///     transient losses in the SAME bounded rerun inventory (AC20-AC23),
///     so the leg heals green; the projections are trusted ONLY when the
///     attempt's reporter log exists (a missing log never widens the
///     inventory);
///   - keeps real assertion failures loud — they join the rerun and fail
///     it again (AC21), never masked by a healed transient.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

const scriptPath = 'scripts/load_drop_retry.sh';

/// The two loader-drop shapes observed on issue #2331 (occ1/occ5 = reset,
/// occ2/occ3/occ4/occ6 = closed-header; both `uri` spellings appear).
const droppedClosedHeader =
    'Failed to load "test/cli/dropped_test.dart": Connection closed before full header was received, uri = http://127.0.0.1:42491/as8k8g_yb50=/ws';
const droppedConnReset =
    'Failed to load "test/cli/wire_serve_test.dart": Connection reset by peer, uri=http://127.0.0.1:46295/x/ws';

/// Minimal dart-json file-reporter fixture: one real suite with one failing
/// test (resolved via the suite map) and one hidden `loading <path>` error
/// (load failure, resolved from the name — no suite event, the real dart
/// shape for a file that never loaded).
String reporterFixture({
  required String failingSuitePath,
  required String failingCase,
  String? loadingPath,
}) => [
  '{"type":"suite","suite":{"id":7,"path":"$failingSuitePath","platform":"vm"}}',
  if (loadingPath != null)
    '{"type":"testStart","test":{"id":70,"name":"loading $loadingPath","suiteID":99},"time":0}',
  if (loadingPath != null)
    '{"type":"testDone","testID":70,"result":"error","hidden":true,"time":5}',
  '{"type":"testStart","test":{"id":71,"name":"$failingCase","suiteID":7},"time":6}',
  '{"type":"testDone","testID":71,"result":"failure","time":10}',
  '{"type":"done","success":false}',
].join('\n');

/// Stub runner. Invocation 1 prints the MODE's failure output (and, for the
/// reporter-fixture modes, writes the dart-json log the wrapper's
/// --file-reporter flag points at); each later invocation (a rerun) behaves
/// per MODE: real-failure files fail again, pure ws drops heal, and the
/// chained modes model a SECOND drop of a different file / a real failure
/// surfacing in the rerun.
String stubRunner(String tmp) =>
    '''
#!/usr/bin/env bash
C=\$(cat "$tmp/runcount" 2>/dev/null || echo 0)
N=\$((C + 1))
echo "\$N" > "$tmp/runcount"
main=''
for a in "\$@"; do
  case "\$a" in --file-reporter=json:*) main="\${a#--file-reporter=json:}" ;; esac
done
echo "\$*" >> "$tmp/argv.log"
if [ "\$N" -ge 2 ]; then
  case "\$MODE" in
    wedge-abandon-rerun-red)
      echo '$droppedClosedHeader'
      exit 1 ;;
    wedge-slow-rerun)
      # gh-2381 AC24: the rerun writes its retry reporter BEFORE exiting —
      # a slow enough start that a stale-spam watchdog poll would land
      # mid-run (the whole-console spam count insta-killed a healthy
      # rerun; the per-run baseline must not).
      printf '%s\n' '{"type":"done","success":true}' > "\$main"
      sleep 2
      exit 0 ;;
    wedge-heal-evidence)
      # gh-2399 AC26: the rerun records the suites attempt 1 lost (here the
      # budgeted-suite shape: a suite with two completed tests) into the
      # rerun reporter log the consumers never read — the exact shape run
      # 45389186796 shard 2/3 healed with.
      printf '%s\n' '{"type":"suite","suite":{"id":20,"path":"test/integration/trajectory/lost_test.dart","platform":"vm"}}' > "\$main"
      printf '%s\n' '{"type":"testStart","test":{"id":21,"name":"lost case one","suiteID":20,"groupIDs":[]},"time":100}' >> "\$main"
      printf '%s\n' '{"type":"testDone","testID":21,"result":"success","hidden":false,"skipped":false,"time":5000}' >> "\$main"
      printf '%s\n' '{"type":"testStart","test":{"id":22,"name":"lost case two","suiteID":20,"groupIDs":[]},"time":5100}' >> "\$main"
      printf '%s\n' '{"type":"testDone","testID":22,"result":"success","hidden":false,"skipped":false,"time":7000}' >> "\$main"
      printf '%s\n' '{"type":"done","success":true}' >> "\$main"
      exit 0 ;;
    drop-then-drop-other)
      if [ "\$N" -eq 2 ]; then
        echo 'Failed to load "test/cli/b_drop_test.dart": Connection reset by peer, uri=http://127.0.0.1:3/c/ws'
        exit 1
      fi
      exit 0 ;;
    drop-then-assert)
      echo '[E] Expected: true'
      echo '  Actual: false'
      exit 1 ;;
    backoff-drop-once) exit 0 ;;
    drop-always)
      echo '$droppedClosedHeader'
      exit 1 ;;
  esac
  case "\$*" in
    *b_two_test*|*ok_test*|*rep_only_test*) exit 1 ;;
  esac
  exit 0
fi
case "\$MODE" in
  ok) exit 0 ;;
  slow-ok)
    # gh-2381 review round 2 (AC25): a HEALTHY run whose whole duration
    # the exit-handshake watchdog lives through — the wrapper tree must
    # spend near-zero CPU waiting (the watchdog poll timer must block,
    # never busy-spin).
    sleep 3
    exit 0 ;;
  drop-closed-header)
    echo '$droppedClosedHeader'
    exit 1 ;;
  drop-conn-reset)
    echo '$droppedConnReset'
    exit 1 ;;
  drop-always)
    echo '$droppedClosedHeader'
    exit 1 ;;
  assert-fail)
    echo '[E] Expected: true'
    echo '  Actual: false'
    exit 1 ;;
  ws-no-path)
    echo 'socket error: Connection reset by peer'
    exit 1 ;;
  drop-two-plus-compile-error)
    printf '%s\\n' '${reporterFixture(failingSuitePath: "test/b_two_test.dart", failingCase: "loading test/b_two_test.dart", loadingPath: "test/b_two_test.dart")}' > "\$main"
    echo 'Failed to load "test/a_one_test.dart": Connection closed before full header was received, uri = http://127.0.0.1:1/a/ws'
    echo 'Failed to load "test/b_two_test.dart": Error: Compilation failed'
    echo 'Failed to load "test/c_three_test.dart": Connection reset by peer, uri=http://127.0.0.1:2/b/ws'
    exit 1 ;;
  assert-fail-plus-drop)
    printf '%s\\n' '${reporterFixture(failingSuitePath: "test/cli/ok_test.dart", failingCase: "the real case", loadingPath: "test/cli/dropped_test.dart")}' > "\$main"
    echo '00:01 +0 -1: test/cli/ok_test.dart [E]'
    echo '  Expected: true'
    echo '   Actual: false'
    echo '$droppedClosedHeader'
    exit 1 ;;
  rep-only-union)
    printf '%s\\n' '${reporterFixture(failingSuitePath: "test/rep_only_test.dart", failingCase: "reporter-only failure", loadingPath: "test/cli/dropped_test.dart")}' > "\$main"
    echo '$droppedClosedHeader'
    exit 1 ;;
  drop-then-drop-other)
    echo 'Failed to load "test/cli/a_drop_test.dart": Connection closed before full header was received, uri = http://127.0.0.1:4/d/ws'
    exit 1 ;;
  drop-then-assert)
    echo 'Failed to load "test/cli/a_drop_test.dart": Connection closed before full header was received, uri = http://127.0.0.1:5/e/ws'
    exit 1 ;;
  backoff-drop-once)
    echo 'Failed to load "test/cli/a_drop_test.dart": Connection reset by peer, uri=http://127.0.0.1:6/f/ws'
    exit 1 ;;
  wedge-abandon|wedge-abandon-rerun-red|wedge-abandon-coverage)
    # gh-2381 AC20/AC21: the engine-abandonment wedge — the reporter
    # records healthy + a suite whose test STARTED but never finished,
    # then sustained exit-handshake spam and the process never exits.
    # gh-2879 rework (run 528406899 PTY shard 2/3): the wedge-abandon-
    # coverage variant also writes per-suite coverage files — one valid,
    # one 0-byte and one mid-write truncated — the exact state a SIGKILL
    # lands mid-coverage-write. Only the COV-carrying invocation writes
    # them (AC20/AC21 leave the coverage dir alone).
    if [ -n "\${COV:-}" ]; then
      mkdir -p "\$COV"
      printf '%s\n' '{"hits":{"lib/src/cli/agent_cli_steering.dart":[1,2]}}' > "\$COV/valid.json"
      : > "\$COV/truncated.json"
      printf '{"hits":' > "\$COV/truncated-midwrite.json"
    fi
    printf '%s\n' '{"type":"suite","suite":{"id":1,"path":"test/healthy_test.dart","platform":"vm"}}' > "\$main"
    printf '%s\n' '{"type":"suite","suite":{"id":2,"path":"test/countdown_test.dart","platform":"vm"}}' >> "\$main"
    printf '%s\n' '{"type":"testStart","test":{"id":10,"name":"healthy case","suiteID":1,"groupIDs":[]},"time":0}' >> "\$main"
    printf '%s\n' '{"type":"testDone","testID":10,"result":"success","hidden":false,"skipped":false,"time":5}' >> "\$main"
    printf '%s\n' '{"type":"testStart","test":{"id":11,"name":"ten jobs","suiteID":2,"groupIDs":[]},"time":6}' >> "\$main"
    printf '%s\n' '{"type":"allSuites","count":3,"time":12}' >> "\$main"
    printf '%s\n' '{"type":"done","success":true}' >> "\$main"
    echo 'Attempt:1 waiting for isolate _waitForExitCode to check in'
    echo 'Attempt:2 waiting for isolate _waitForExitCode to check in'
    echo 'Attempt:3 waiting for isolate _waitForExitCode to check in'
    sleep 300
    exit 0 ;;
  wedge-slow-rerun)
    printf '%s\n' '{"type":"suite","suite":{"id":1,"path":"test/healthy_test.dart","platform":"vm"}}' > "\$main"
    printf '%s\n' '{"type":"testStart","test":{"id":10,"name":"healthy case","suiteID":1,"groupIDs":[]},"time":0}' >> "\$main"
    printf '%s\n' '{"type":"testDone","testID":10,"result":"success","hidden":false,"skipped":false,"time":5}' >> "\$main"
    printf '%s\n' '{"type":"done","success":true}' >> "\$main"
    echo 'Attempt:1 waiting for isolate _waitForExitCode to check in'
    echo 'Attempt:2 waiting for isolate _waitForExitCode to check in'
    echo 'Attempt:3 waiting for isolate _waitForExitCode to check in'
    sleep 300
    exit 0 ;;
  wedge-heal-evidence)
    # gh-2399 AC26 attempt 1: the engine-abandonment wedge — a healthy
    # suite completes, a second suite's test starts and never finishes
    # (the whole suite is lost mid-run), then the exit-handshake wedge
    # hangs the runner. The main reporter log stays a TRUNCATED
    # attempt-1 stream (no done event) — the lost suite's spans exist
    # only in the rerun log the wrapper is about to write. This is the
    # exact shape of run 45389186796 (v1.0.772) PTY shard 2/3: the #928
    # duration gate reads the main json only and phantom-failed
    # "budgeted suite did not run" for suites the rerun ran green.
    printf '%s\n' '{"type":"suite","suite":{"id":1,"path":"test/healthy_test.dart","platform":"vm"}}' > "\$main"
    printf '%s\n' '{"type":"suite","suite":{"id":2,"path":"test/integration/trajectory/lost_test.dart","platform":"vm"}}' >> "\$main"
    printf '%s\n' '{"type":"testStart","test":{"id":10,"name":"healthy case","suiteID":1,"groupIDs":[]},"time":0}' >> "\$main"
    printf '%s\n' '{"type":"testDone","testID":10,"result":"success","hidden":false,"skipped":false,"time":5}' >> "\$main"
    printf '%s\n' '{"type":"testStart","test":{"id":11,"name":"lost case one","suiteID":2,"groupIDs":[]},"time":6}' >> "\$main"
    printf '%s\n' '{"type":"allSuites","count":3,"time":12}' >> "\$main"
    echo 'Attempt:1 waiting for isolate _waitForExitCode to check in'
    echo 'Attempt:2 waiting for isolate _waitForExitCode to check in'
    sleep 300
    exit 0 ;;
  unfinished-exit70)
    # gh-2381 AC22: the engine died mid-queue (coverage-gather crash) but
    # the process EXITED (no pty2 children to wedge the handshake) — the
    # reporter shows a test started, never finished, exit 70 (software).
    printf '%s\n' '{"type":"suite","suite":{"id":3,"path":"test/inflight_test.dart","platform":"vm"}}' > "\$main"
    printf '%s\n' '{"type":"testStart","test":{"id":20,"name":"in flight","suiteID":3,"groupIDs":[]},"time":0}' >> "\$main"
    printf '%s\n' '{"type":"allSuites","count":1,"time":1}' >> "\$main"
    printf '%s\n' '{"type":"done","success":false}' >> "\$main"
    exit 70 ;;
  never-loaded-exit70)
    # gh-2381 AC23: whole suites never loaded — the invocation planned
    # them, the reporter has a suite event for the healthy one only.
    printf '%s\n' '{"type":"suite","suite":{"id":4,"path":"test/healthy_test.dart","platform":"vm"}}' > "\$main"
    printf '%s\n' '{"type":"testStart","test":{"id":30,"name":"healthy","suiteID":4,"groupIDs":[]},"time":0}' >> "\$main"
    printf '%s\n' '{"type":"testDone","testID":30,"result":"success","hidden":false,"skipped":false,"time":5}' >> "\$main"
    printf '%s\n' '{"type":"allSuites","count":2,"time":6}' >> "\$main"
    printf '%s\n' '{"type":"done","success":false}' >> "\$main"
    exit 70 ;;
  *) echo "unknown MODE \$MODE" >&2; exit 3 ;;
esac
''';

Future<ProcessResult> runWrapper(
  String tmp, {
  required String mode,
  String targets = 'test/cli/first_test.dart test/cli/second_test.dart',
  Map<String, String> env = const {},
  String? pathPrefix,
  String? coverageDir,
}) async {
  final stub = File('$tmp/stub_runner.sh')..writeAsStringSync(stubRunner(tmp));
  return Process.run(
    'bash',
    [
      scriptPath,
      '$tmp/main.json',
      '$tmp/retry.json',
      '--',
      'bash',
      stub.path,
      '--exclude-tags',
      'integration',
      '--concurrency=4',
      if (coverageDir != null) '--coverage=$coverageDir',
      '--file-reporter=json:$tmp/main.json',
      targets,
    ],
    environment: {
      'MODE': mode,
      // Backoff off by default — the ladder itself is pinned by AC12
      // through a stubbed `sleep`, never by wall-clock waits.
      'LOAD_DROP_RETRY_BACKOFF_S': '0',
      ...env,
      if (pathPrefix != null)
        'PATH': '$pathPrefix:${Platform.environment['PATH']}',
    },
  );
}

List<String> invocations(String tmp) => File('$tmp/argv.log').readAsLinesSync();

/// gh-2404: `/usr/bin/time` is GNU on Linux CI but BSD on macOS. GNU takes
/// `-f '%U %S'`; BSD has no `-f` (`illegal option -- f`, exit 1) and takes
/// `-l`. `--version` exits 0 only on GNU (BSD prints usage, exits 1).
bool gnuTime() => Process.runSync('/usr/bin/time', ['--version']).exitCode == 0;

/// CPU user+sys seconds from `/usr/bin/time` output — parses BOTH shapes:
/// GNU `-f '%U %S'` (`0.01 0.02`) and BSD `-l` (the `x real x user x sys`
/// line, before the rusage rows). Throws on an unparsable shape — never a
/// silent 0.
double parseCpuSeconds(String output) {
  final bsd = RegExp(
    r'^\s*([\d.]+) real\s+([\d.]+) user\s+([\d.]+) sys\s*$',
    multiLine: true,
  ).firstMatch(output);
  if (bsd != null) {
    return double.parse(bsd.group(2)!) + double.parse(bsd.group(3)!);
  }
  for (final line in output.trim().split('\n')) {
    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length == 2 &&
        double.tryParse(parts[0]) != null &&
        double.tryParse(parts[1]) != null) {
      return double.parse(parts[0]) + double.parse(parts[1]);
    }
  }
  throw FormatException('unparsable /usr/bin/time output: "$output"');
}

void main() {
  late Directory tmp;
  setUp(() {
    tmp = Directory.systemTemp.createTempSync('load_drop_retry_test');
    File('${tmp.path}/argv.log').writeAsStringSync('');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('AC1 green run passes through with a single invocation', () async {
    final r = await runWrapper(tmp.path, mode: 'ok');
    expect(r.exitCode, 0);
    expect(invocations(tmp.path), hasLength(1));
  });

  test('AC2 closed-header drop heals: rerun runs ONLY the dropped file once, '
      'retry reporter replaces the main reporter, flags preserved', () async {
    final r = await runWrapper(tmp.path, mode: 'drop-closed-header');
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    expect(r.stderr, contains('healed'));
    final calls = invocations(tmp.path);
    expect(calls, hasLength(2));
    // Rerun argv: the dropped file ONLY — the healthy target from attempt 1
    // must not re-run. (The stub writes no reporter log, so this also pins
    // the console-derived fallback when the attempt-1 log is absent.)
    expect(
      calls[1],
      contains('test/cli/dropped_test.dart'),
      reason: 'rerun must target the dropped file',
    );
    expect(
      calls[1],
      isNot(contains('test/cli/first_test.dart')),
      reason: 'rerun must NOT re-run healthy files',
    );
    expect(calls[1], contains('--file-reporter=json:${tmp.path}/retry.json'));
    expect(
      calls[1],
      isNot(contains('--file-reporter=json:${tmp.path}/main.json')),
      reason: 'the rerun must never clobber the main reporter log',
    );
    expect(calls[1], contains('--concurrency=4'));
    expect(calls[1], contains('--exclude-tags integration'));
  });

  test('AC3 conn-reset drop heals too (both observed signatures)', () async {
    final r = await runWrapper(tmp.path, mode: 'drop-conn-reset');
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    expect(invocations(tmp.path), hasLength(2));
  });

  test(
    'AC4 a real assertion failure alone never reruns — stays loud',
    () async {
      final r = await runWrapper(tmp.path, mode: 'assert-fail');
      expect(r.exitCode, isNot(0));
      expect(r.stdout, contains('Expected: true'));
      expect(invocations(tmp.path), hasLength(1));
    },
  );

  test(
    'AC5 ws signature without a failed-file inventory never reruns blind',
    () async {
      final r = await runWrapper(tmp.path, mode: 'ws-no-path');
      expect(r.exitCode, isNot(0));
      expect(invocations(tmp.path), hasLength(1));
    },
  );

  test('AC6 a drop-always runner reds after MAX_RERUNS reruns — bounded, '
      'never an unbounded loop, exit code preserved', () async {
    final r = await runWrapper(tmp.path, mode: 'drop-always');
    expect(r.exitCode, 1, reason: 'the last attempt\'s exit code surfaces');
    expect(r.stderr, contains('still red after 2 rerun'));
    expect(invocations(tmp.path), hasLength(3), reason: '1 + MAX_RERUNS');
  });

  test('AC7 co-occurring compile-error load failure joins the rerun and '
      'keeps the shard red (review round 1, blocking variant 2)', () async {
    final r = await runWrapper(
      tmp.path,
      mode: 'drop-two-plus-compile-error',
      targets:
          'test/a_one_test.dart test/b_two_test.dart test/c_three_test.dart',
    );
    // Precise targeting is not enough: a deterministic compile-error load
    // failure from attempt 1 must be IN the rerun and fail it again.
    expect(r.exitCode, isNot(0), reason: 'stderr: ${r.stderr}');
    final calls = invocations(tmp.path);
    expect(calls, hasLength(2));
    expect(calls[1], contains('test/a_one_test.dart'));
    expect(calls[1], contains('test/c_three_test.dart'));
    expect(
      calls[1],
      contains('test/b_two_test.dart'),
      reason:
          'the compile-error file comes from the attempt-1 reporter log '
          '(gate_failed_targets.py) — the rerun must include it',
    );
  });

  test(
    'AC8 assertion failure + ws drop in one run: rerun includes the '
    'failing suite, shard stays RED (review round 1, blocking variant 1)',
    () async {
      final r = await runWrapper(tmp.path, mode: 'assert-fail-plus-drop');
      expect(r.exitCode, isNot(0), reason: 'stderr: ${r.stderr}');
      final calls = invocations(tmp.path);
      expect(calls, hasLength(2));
      expect(
        calls[1],
        contains('test/cli/ok_test.dart'),
        reason:
            'the genuinely failing suite must rerun — a healed dropped '
            'file alone must never green-light the shard',
      );
      expect(calls[1], contains('test/cli/dropped_test.dart'));
    },
  );

  test('AC9 the rerun inventory unions both sources: a reporter-only failed '
      'suite rides along with the console-derived dropped file', () async {
    final r = await runWrapper(tmp.path, mode: 'rep-only-union');
    expect(r.exitCode, isNot(0), reason: 'stderr: ${r.stderr}');
    final calls = invocations(tmp.path);
    expect(calls, hasLength(2));
    expect(
      calls[1],
      contains('test/rep_only_test.dart'),
      reason:
          'failed suite present ONLY in the attempt-1 reporter log '
          '(gate_failed_targets.py) must join the rerun',
    );
    expect(
      calls[1],
      contains('test/cli/dropped_test.dart'),
      reason: 'console-derived ws drop stays a rerun target',
    );
  });

  test('AC10 a chained drop heals across attempts: rerun 1 drops a DIFFERENT '
      'file, rerun 2 targets only that file and heals', () async {
    final r = await runWrapper(tmp.path, mode: 'drop-then-drop-other');
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    expect(r.stderr, contains('healed'));
    expect(r.stderr, contains('rerun 2/2'));
    final calls = invocations(tmp.path);
    expect(calls, hasLength(3));
    expect(
      calls[1],
      contains('test/cli/a_drop_test.dart'),
      reason: 'rerun 1 targets attempt-1\'s dropped file',
    );
    expect(calls[1], isNot(contains('test/cli/b_drop_test.dart')));
    expect(
      calls[2],
      contains('test/cli/b_drop_test.dart'),
      reason:
          'rerun 2 targets the file rerun 1 dropped — detected from '
          'rerun 1\'s OWN console segment',
    );
    expect(
      calls[2],
      isNot(contains('test/cli/a_drop_test.dart')),
      reason:
          'per-attempt detection: attempt-1\'s healed signature line must '
          'never re-arm the loop or re-run its file',
    );
    expect(
      calls[2],
      contains('--file-reporter=json:${tmp.path}/retry.json.rerun2'),
      reason: 'each rerun writes its own evidence log',
    );
  });

  test('AC11 a red rerun WITHOUT the signature stops the loop — real '
      'failures in a rerun stay loud and buy no extra attempts', () async {
    final r = await runWrapper(tmp.path, mode: 'drop-then-assert');
    expect(r.exitCode, 1);
    expect(r.stderr, contains('no loopback-ws drop signature'));
    expect(invocations(tmp.path), hasLength(2));
  });

  test('AC12 the drain backoff waits before each rerun and doubles — '
      'observable via the sleep invocations', () async {
    Directory('${tmp.path}/bin').createSync();
    File('${tmp.path}/bin/sleep').writeAsStringSync(
      '#!/usr/bin/env bash\necho "\$*" >> ${tmp.path}/sleep.log\n',
    );
    Process.runSync('chmod', ['755', '${tmp.path}/bin/sleep']);
    final r = await runWrapper(
      tmp.path,
      mode: 'drop-then-drop-other',
      env: {'LOAD_DROP_RETRY_BACKOFF_S': '7'},
      pathPrefix: '${tmp.path}/bin',
    );
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    expect(
      File('${tmp.path}/sleep.log').readAsLinesSync(),
      ['7', '14'],
      reason:
          'one sleep before the rerun (7s), doubling on a second '
          'rerun (14s) — the drain ladder',
    );
  });

  test(
    'AC13 non-integer retry knobs fall back to the documented defaults',
    () async {
      for (final invalid in ['5s', 'abc']) {
        final caseDir = Directory('${tmp.path}/knobs-$invalid')..createSync();
        Directory('${caseDir.path}/bin').createSync();
        File('${caseDir.path}/bin/sleep').writeAsStringSync(
          '#!/usr/bin/env bash\necho "\$*" >> ${caseDir.path}/sleep.log\n',
        );
        Process.runSync('chmod', ['755', '${caseDir.path}/bin/sleep']);
        final r = await runWrapper(
          caseDir.path,
          mode: 'drop-then-drop-other',
          env: {
            'LOAD_DROP_RETRY_BACKOFF_S': invalid,
            'LOAD_DROP_RETRY_MAX_RERUNS': invalid,
          },
          pathPrefix: '${caseDir.path}/bin',
        );
        expect(
          r.exitCode,
          0,
          reason: 'knobs=$invalid must not disable healing: ${r.stderr}',
        );
        expect(r.stderr, contains('rerun 2/2'));
        expect(invocations(caseDir.path), hasLength(3));
        expect(File('${caseDir.path}/sleep.log').readAsLinesSync(), [
          '5',
          '10',
        ], reason: 'knobs=$invalid uses BACKOFF=5 and doubles it normally');
      }
    },
  );

  // ── gh-2381: the engine-abandonment wedge (run 45200064457, PTY shard
  //    2/3). A coverage-gather crash killed Engine.run() mid-queue: three
  //    tests in flight (their tearDowns never ran — live pty2 children),
  //    ten queued suites never loaded, and the process hung forever at
  //    exit (`Attempt:N waiting for isolate _waitForExitCode to check in`,
  //    40-minute timeout-kill, shard conclusion `cancelled`). The wrapper
  //    must (a) SIGKILL the wedged runner's process group once the
  //    exit-handshake spam is sustained on the attempt's OWN fresh console
  //    output — the evidence is already in the reporter — and (b) treat
  //    the abandoned inventory (unfinished tests + never-loaded targets)
  //    as transient losses in the same bounded rerun budget so the leg
  //    HEALS green instead of burning the shard.
  test('AC20 the exit-handshake wedge is killed and the abandoned '
      'inventory reruns once (heals)', () async {
    final r = await runWrapper(
      tmp.path,
      mode: 'wedge-abandon',
      targets:
          'test/healthy_test.dart test/countdown_test.dart test/never_loaded_test.dart',
      env: {'LOAD_DROP_RETRY_SPAM_LIMIT': '2'},
    );
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    expect(r.stderr, contains('exit-handshake wedge'));
    expect(r.stderr, contains('healed'));
    expect(
      RegExp(
        '^load_drop_retry: exit-handshake wedge',
        multiLine: true,
      ).allMatches(r.stderr.toString()),
      hasLength(1),
      // Anchored on the message prefix: bash 3.2's job notice for a TERMed
      // watchdog quotes the whole subshell source (phrase included) and
      // must not count as a second kill (gh-2404).
      reason: 'exactly ONE wedge kill — attempt 1 only',
    );
    final calls = invocations(tmp.path);
    expect(calls, hasLength(2), reason: 'exactly one rerun');
    expect(calls[1], contains('test/countdown_test.dart'));
    expect(calls[1], contains('test/never_loaded_test.dart'));
    expect(
      calls[1],
      isNot(contains('test/healthy_test.dart')),
      reason: 'the suite that finished its tests is done',
    );
    expect(calls[1], contains('--file-reporter=json:${tmp.path}/retry.json'));
    expect(
      calls[1],
      isNot(contains('--file-reporter=json:${tmp.path}/main.json')),
    );
  });

  test('AC21 the wedge rerun that fails again stays red — bounded, never '
      'masked by a healed transient', () async {
    final r = await runWrapper(
      tmp.path,
      mode: 'wedge-abandon-rerun-red',
      targets:
          'test/healthy_test.dart test/countdown_test.dart test/never_loaded_test.dart',
      env: {
        'LOAD_DROP_RETRY_SPAM_LIMIT': '2',
        'LOAD_DROP_RETRY_MAX_RERUNS': '1',
      },
    );
    expect(r.exitCode, isNot(0), reason: 'stderr: ${r.stderr}');
    expect(r.stderr, contains('still red'));
    expect(invocations(tmp.path), hasLength(2));
  });

  test('AC22 unfinished tests alone (started, never finished, exit 70) '
      'trigger the abandonment rerun', () async {
    // Targets-consistent fixture (review round 2 digest): the in-flight
    // suite IS an invocation target — real in-flight suites always are.
    // The suite is loaded (a suite event exists), so the never-loaded
    // complement is empty and the rerun triggers on the --unfinished
    // projection ALONE.
    final r = await runWrapper(
      tmp.path,
      mode: 'unfinished-exit70',
      targets: 'test/inflight_test.dart',
    );
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    final calls = invocations(tmp.path);
    expect(calls, hasLength(2));
    expect(calls[1], contains('test/inflight_test.dart'));
  });

  test('AC23 never-loaded targets (a planned suite with no suite event) '
      'join the abandonment rerun', () async {
    final r = await runWrapper(
      tmp.path,
      mode: 'never-loaded-exit70',
      targets: 'test/healthy_test.dart test/never_loaded_test.dart',
    );
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    final calls = invocations(tmp.path);
    expect(calls, hasLength(2));
    expect(calls[1], contains('test/never_loaded_test.dart'));
    expect(calls[1], isNot(contains('test/healthy_test.dart')));
  });

  test('AC24 the rerun is never insta-killed by attempt-1 spam already in '
      'the shared console (the --append baseline)', () async {
    final r = await runWrapper(
      tmp.path,
      mode: 'wedge-slow-rerun',
      env: {'LOAD_DROP_RETRY_SPAM_LIMIT': '2'},
    );
    final stderrText = r.stderr.toString();
    expect(r.exitCode, 0, reason: 'stderr: $stderrText');
    expect(stderrText, contains('healed'));
    expect(
      RegExp(
        '^load_drop_retry: exit-handshake wedge',
        multiLine: true,
      ).allMatches(stderrText),
      hasLength(1),
      // Same anchor rationale as AC20 (gh-2404): bash 3.2's TERMed-watchdog
      // job notice quotes the phrase and must not count as a second kill.
      reason: 'exactly ONE wedge kill — attempt 1 only',
    );
    expect(invocations(tmp.path), hasLength(2));
  });

  test(
    'AC25 the watchdog poll timer never busy-spins: a healthy 3s run '
    'consumes near-zero wrapper-tree CPU and leaks no redirect error',
    () async {
      // gh-2381 review round 2 (IMPORTANT, both rounds): the watchdog's
      // `read -t 1 -u 3` timer read /dev/zero, which never blocks — the
      // builtin looped on instant read() syscalls for the attempt's whole
      // lifetime, pinning ~1 core (measured 3.21 CPU-s over a 3 s wall run
      // on the round-2 head). The timer must BLOCK: a healthy run's
      // wrapper tree (bash + watchdog subshell + tail/grep polls) spends
      // near-zero CPU while the runner sleeps. Measured with
      // /usr/bin/time over the wrapper process tree (user + sys, children
      // reaped before the wrapper exits — the watchdog subshell is killed
      // and reaped by then). The same fresh-invocation run also pins the
      // round-2 digest stderr leak: the spam baseline is computed before
      // tee starts, so `wc -c <` never hits a not-yet-created console.
      if (!File('/usr/bin/time').existsSync()) {
        return; // no measurement tool on this host — nothing to assert
      }
      // gh-2404: feature-detect GNU vs BSD time — BSD (macOS) has no -f
      // (`illegal option -- f`, exit 1); use -l there and parse the
      // `x real x user x sys` line.
      final cpuFile = '${tmp.path}/cpu.txt';
      final gnuDetected = gnuTime();
      final stub = File('${tmp.path}/stub_runner.sh')
        ..writeAsStringSync(stubRunner(tmp.path));
      final watch = Stopwatch()..start();
      final r = await Process.run(
        '/usr/bin/time',
        [
          if (gnuDetected) ...['-f', '%U %S'] else '-l',
          '-o',
          cpuFile,
          'bash',
          scriptPath,
          '${tmp.path}/main.json',
          '${tmp.path}/retry.json',
          '--',
          'bash',
          stub.path,
          '--exclude-tags',
          'integration',
          '--concurrency=4',
          '--file-reporter=json:${tmp.path}/main.json',
          'test/cli/first_test.dart test/cli/second_test.dart',
        ],
        environment: {'MODE': 'slow-ok', 'LOAD_DROP_RETRY_BACKOFF_S': '0'},
      );
      watch.stop();
      final wall = watch.elapsedMilliseconds / 1000;
      expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
      expect(invocations(tmp.path), hasLength(1), reason: 'green single run');
      expect(
        wall,
        greaterThanOrEqualTo(2.5),
        reason: 'the stub slept ~3s — the watchdog lived through it',
      );
      final cpuText = File(cpuFile).readAsStringSync();
      final cpu = parseCpuSeconds(cpuText);
      expect(
        cpu,
        lessThan(wall * 0.5),
        reason:
            'wrapper-tree CPU $cpu s over $wall s wall — a busy-spinning '
            'poll timer pins ~1 core (CPU ≈ wall); a blocking timer is '
            'near-zero. time output: "$cpuText"',
      );
      expect(
        r.stderr.toString(),
        isNot(contains('No such file or directory')),
        reason:
            'the fresh first invocation computes its spam baseline '
            'before tee starts — no failing `wc -c <` redirect error '
            'leaks to stderr',
      );
    },
  );

  // ── gh-2399: the healed shard's evidence must be COMPLETE. The #928
  //    duration-budget gate (pty-coverage-gate) reads ONLY the main
  //    reporter log, and the gh-1300 shard-budget gate + junit conversion
  //    read the same artifact. After a wedge heal the attempt-1 log is a
  //    truncated stream (SIGKILL mid-run — run 45389186796 shard 2/3
  //    ended at t=33s while the rerun ran to 12:03:20 green), so suites
  //    present only in `<retry-log>.rerunK` phantom-fail the gate as
  //    "budgeted suite did not run". On a green heal the wrapper must fold
  //    every surviving rerun log into the main log — dedup per (suite
  //    path, test name), the LATEST attempt's span wins, so a re-run file
  //    is never double-counted — after preserving the raw attempt-1 bytes
  //    beside it. The rerun logs themselves stay untouched (rerun
  //    evidence), and the shard verdict logic is unchanged.
  test('AC26 a green heal folds the rerun evidence into the main reporter '
      'log and preserves raw attempt-1 bytes', () async {
    final r = await runWrapper(
      tmp.path,
      mode: 'wedge-heal-evidence',
      targets:
          'test/healthy_test.dart test/integration/trajectory/lost_test.dart',
      env: {'LOAD_DROP_RETRY_SPAM_LIMIT': '2'},
    );
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    expect(r.stderr, contains('healed'));
    expect(invocations(tmp.path), hasLength(2));

    List<Map<String, dynamic>> events(String path) => [
      for (final line in File(path).readAsLinesSync())
        if (line.trim().isNotEmpty) jsonDecode(line) as Map<String, dynamic>,
    ];

    // The merged main log now carries the lost suite the rerun ran.
    final merged = events('${tmp.path}/main.json');
    final mergedPaths = [
      for (final ev in merged)
        if (ev['type'] == 'suite') (ev['suite'] as Map)['path'] as String,
    ];
    expect(
      mergedPaths,
      contains('test/integration/trajectory/lost_test.dart'),
      reason:
          'the duration-gate consumer must see the suite the rerun ran — '
          'without the fold it phantom-fails "budgeted suite did not run" '
          '(gh-2399, run 45389186796)',
    );
    // Spans: the rerun's completed tests with their rerun durations.
    // "lost case one" started in attempt 1 (testStart, never finished) and
    // completed in the rerun (time 1000→5000 = 4.9 s); the fold must keep
    // exactly one span per (suite, name).
    double span(String suitePath, String name) {
      final suites = <int, String>{
        for (final ev in merged)
          if (ev['type'] == 'suite')
            (ev['suite'] as Map)['id'] as int:
                (ev['suite'] as Map)['path'] as String,
      };
      final starts = <int, List<dynamic>>{
        for (final ev in merged)
          if (ev['type'] == 'testStart')
            (ev['test'] as Map)['id'] as int: [
              (ev['test'] as Map)['name'] as String,
              suites[(ev['test'] as Map)['suiteID']],
              ev['time'] as int,
            ],
      };
      for (final ev in merged) {
        if (ev['type'] != 'testDone') continue;
        final start = starts[ev['testID']];
        if (start == null) continue;
        if (start[0] == name && start[1] == suitePath) {
          return ((ev['time'] as int) - (start[2] as int)) / 1000.0;
        }
      }
      throw StateError('no span for $suitePath::$name');
    }

    expect(
      span('test/integration/trajectory/lost_test.dart', 'lost case one'),
      closeTo(4.9, 0.001),
      reason: 'the rerun span wins over attempt-1\'s unfinished start',
    );
    expect(
      span('test/integration/trajectory/lost_test.dart', 'lost case two'),
      closeTo(1.9, 0.001),
    );
    expect(
      span('test/healthy_test.dart', 'healthy case'),
      closeTo(0.005, 0.001),
      reason: 'attempt-1 spans of suites the rerun never touched survive',
    );
    // A valid stream ends with a done event (the truncated attempt-1 log
    // had none).
    expect(merged.last['type'], 'done');

    // Raw attempt-1 evidence is preserved beside the merged log: the
    // truncated stream (healthy span, unfinished lost start, allSuites,
    // NO lost testDone).
    final attempt1 = events('${tmp.path}/main.json.attempt1');
    expect(
      attempt1.any(
        (ev) =>
            ev['type'] == 'suite' &&
            (ev['suite'] as Map)['path'] ==
                'test/integration/trajectory/lost_test.dart',
      ),
      isTrue,
      reason: 'the truncated attempt-1 stream is byte-preserved',
    );
    expect(
      attempt1.any((ev) => ev['type'] == 'testDone' && ev['testID'] == 11),
      isFalse,
      reason: 'attempt-1 never finished "lost case one" — raw evidence',
    );

    // Rerun evidence logs stay untouched (rerun-evidence only).
    final rerun = events('${tmp.path}/retry.json.rerun1');
    expect(
      rerun.any((ev) => ev['type'] == 'testDone' && ev['testID'] == 22),
      isTrue,
    );
  });

  test('AC27 a fold RENAME failure stays loud and never flips a green-healed '
      'shard red (set -e must not exit on the mv)', () async {
    // A transient storage failure (the gh-1412 blob-storage class) hits
    // exactly the success-path `mv -f <main>.merged.$$ <main>`: the stub
    // fails only the fold rename and passes everything else through.
    final stubBin = Directory('${tmp.path}/stubbin')..createSync();
    final stubMv = File('${stubBin.path}/mv')
      ..writeAsStringSync('''
#!/usr/bin/env bash
case "\$*" in
  *main.json.merged*)
    echo "mv: cannot rename: simulated transient storage failure" >&2
    exit 1 ;;
  *) exec /usr/bin/mv "\$@" ;;
esac
''');
    Process.runSync('chmod', ['+x', stubMv.path]);
    final r = await runWrapper(
      tmp.path,
      mode: 'wedge-heal-evidence',
      targets:
          'test/healthy_test.dart test/integration/trajectory/lost_test.dart',
      env: {'LOAD_DROP_RETRY_SPAM_LIMIT': '2'},
      pathPrefix: stubBin.path,
    );
    // The shard healed green — a fold rename failure must not exit the
    // wrapper (set -euo pipefail) at mv's status.
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    expect(r.stderr, contains('healed'));
    // The failure is loud, per the fold-failure invariant.
    expect(r.stderr, contains('WARNING'));
    expect(r.stderr, contains('fold rename failed'));
    // The main log keeps attempt-1's truncated stream (never a partial
    // rename): no rerun span landed (attempt-1 never finished "lost case
    // one" — its testID was 11; the rerun's spans are 21/22) and no done
    // event was synthesised.
    final mainText = File('${tmp.path}/main.json').readAsStringSync();
    expect(mainText, isNot(contains('"testID":21')));
    expect(mainText, isNot(contains('"testID":22')));
    expect(mainText, isNot(contains('"type":"done"')));
  });

  // ── gh-2404: /usr/bin/time portability. GNU time (Linux CI) takes
  //    -f '%U %S'; BSD time (macOS) has no -f (illegal option -- f, exit
  //    1) and takes -l — the pre-fix AC25 hardcode made every macOS local
  //    commit red while CI stayed green, defeating hook/CI parity.
  test('gh-2404 the time parser reads BOTH GNU and BSD output shapes '
      '(and fails loud on neither)', () {
    // GNU -f '%U %S' — the -o file holds exactly one line.
    expect(parseCpuSeconds('0.01 0.02\n'), closeTo(0.03, 1e-9));
    // BSD -l — the real/user/sys line followed by rusage rows.
    expect(
      parseCpuSeconds(
        '        1.20 real         0.80 user         0.30 sys\n'
        '             1261568  maximum resident set size\n'
        '                   0  messages sent\n',
      ),
      closeTo(1.1, 1e-9),
    );
    // An unparsable shape must throw — never a silent 0 CPU.
    expect(() => parseCpuSeconds(''), throwsFormatException);
    expect(() => parseCpuSeconds('garbage\n'), throwsFormatException);
  });

  test('gh-2404 REG guard: no GNU-only /usr/bin/time flags without a BSD '
      'branch under test/scripts', () {
    // The gh-2404 class: a test shells out to /usr/bin/time with GNU-only
    // flags (-f/--format) and no BSD alternative — green on Linux CI, red
    // on every macOS machine (BSD time: `illegal option -- f`, exit 1).
    final offenders = <String>[];
    for (final entry
        in Directory('test/scripts')
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('_test.dart'))) {
      final src = entry.readAsStringSync();
      if (!src.contains('/usr/bin/time')) continue;
      final usesGnuFormat =
          RegExp(r"'-f'").hasMatch(src) || src.contains('--format');
      final hasBsdBranch = src.contains("'-l'") || src.contains("'--version'");
      if (usesGnuFormat && !hasBsdBranch) offenders.add(entry.path);
    }
    expect(
      offenders,
      isEmpty,
      reason:
          'GNU-only /usr/bin/time usage in test/scripts — BSD time (macOS) '
          'has no -f; add the --version feature detect + -l branch (issue '
          '#2404): $offenders',
    );
  });

  test('gh-2879 rework (run 528406899 PTY shard 2/3): the wedge-killed '
      'attempt leaves truncated per-suite coverage json behind — the '
      'wrapper prunes the unparsable files so coverage:format_coverage '
      'cannot wedge the whole job; valid suites survive', () async {
    // The owned CI failure's exact shape: attempt 1 wedges and the
    // watchdog SIGKILLs the runner mid-coverage-write; the retry heals
    // every test (131/131 green), but the shard's `if: always()` lcov
    // step parses EVERY json in coverage/ and died on the truncated
    // file: `FormatException: Unexpected end of input (at character 1)`
    // in HitMap.parseFiles → exit 255 → job red despite zero test
    // failures. The wrapper owns the kill, so it owns the cleanup.
    final cov = '${tmp.path}/coverage';
    final r = await runWrapper(
      tmp.path,
      mode: 'wedge-abandon-coverage',
      targets:
          'test/healthy_test.dart test/countdown_test.dart test/never_loaded_test.dart',
      env: {'LOAD_DROP_RETRY_SPAM_LIMIT': '2', 'COV': cov},
      coverageDir: cov,
    );
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    expect(r.stderr, contains('healed'));
    // The kill landed mid-coverage-write: the 0-byte and mid-write suite
    // jsons are unparsable — pruned.
    expect(
      File('$cov/truncated.json').existsSync(),
      isFalse,
      reason: '0-byte suite json pruned',
    );
    expect(
      File('$cov/truncated-midwrite.json').existsSync(),
      isFalse,
      reason: 'mid-write truncated suite json pruned',
    );
    expect(r.stderr, contains('pruned 2'));
    // The valid suite's hits survive — the lcov merge keeps them.
    expect(File('$cov/valid.json').existsSync(), isTrue);
    expect(File('$cov/valid.json').readAsStringSync(), contains('"hits"'));
  });

  test('gh-2879 rework: the coverage prune is scoped to the wrapped leg — '
      'no --coverage flag, nothing in the dir is touched', () async {
    // The wrapper may only clean the sink ITS dart test leg writes into
    // (the --coverage=<dir> flag in CMD): without the flag the dir is
    // not the runner's sink and the wrapper never touches it.
    final cov = '${tmp.path}/coverage';
    Directory(cov).createSync();
    File('$cov/valid.json').writeAsStringSync('{"hits":{}}');
    File('$cov/not-ours.json').writeAsStringSync('{"hits":');
    final r = await runWrapper(tmp.path, mode: 'ok');
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    expect(r.stderr, isNot(contains('pruned')));
    expect(File('$cov/valid.json').existsSync(), isTrue);
    expect(File('$cov/not-ours.json').existsSync(), isTrue);
  });

  test('gh-2879 rework: a GREEN run with the coverage flag still prunes a '
      'corrupt suite json — the wedge kill is not the only truncation '
      'source', () async {
    final cov = '${tmp.path}/coverage';
    Directory(cov).createSync();
    File('$cov/valid.json').writeAsStringSync('{"hits":{}}');
    File('$cov/corrupt.json').writeAsStringSync('{"hits":');
    final r = await runWrapper(tmp.path, mode: 'ok', coverageDir: cov);
    expect(r.exitCode, 0, reason: 'stderr: ${r.stderr}');
    expect(r.stderr, contains('pruned 1'));
    expect(File('$cov/corrupt.json').existsSync(), isFalse);
    expect(File('$cov/valid.json').existsSync(), isTrue);
    expect(File('$cov/valid.json').readAsStringSync(), contains('"hits"'));
  });
}
