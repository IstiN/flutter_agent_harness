// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// gh-2290: the v1.0.745 release-gate run (4424840840) went red with zero
/// self-heal. A PTY shard's suite VM wedged on the vendored pty2 fork's
/// blocking-`waitpid` isolate (`Attempt:N waiting for isolate
/// _waitForExitCode to check in`, vendor/pty2/lib/src/pty_core.dart:19 —
/// the gh-2208/#2122 wedge class) under arm-pool load; `dart test` never
/// completed, the shard burned its whole 40-minute budget and GitHub
/// concluded the JOB `cancelled` (not `failure`), the quality-gate
/// aggregate failed on `platform_red`, and the ci-red-report leg filed
/// this ticket. The repo's designed remedy for exactly this class — the
/// watchdog ("a timed-out leg means a degraded runner allocation", issue
/// #194 point 4) — never ran: it is `pull_request`-only, and since gh-1537
/// retired main-push CI the v* tag push is the ONLY push arm the workflow
/// receives, i.e. the release gate has no watchdog at all. Even on PRs
/// the trip detector misses this kill mode: it scans
/// `select(.conclusion=="failure")` jobs only, but a job-level timeout
/// kill lands with job conclusion `cancelled` (verified on the two hung
/// shard jobs 134588877581 / 134566192421).
///
/// The fix gives the release path the same degraded-runner self-heal PRs
/// already have:
///  AC1  the watchdog runs on v* tag pushes too (same-repo PR arm kept
///       unchanged),
///  AC2  the trip decision is extracted to a repo script
///       (scripts/watchdog_trip_check.sh) that trips ONLY on the
///       timeout-kill signature — job conclusion `failure` OR `cancelled`
///       with at least one `cancelled` step (the mid-flight cut) and NO
///       `failed` step — or, the gh-2358 runner-death shape, at least one
///       UNCONCLUDED (`null`) step: the v1.0.759 tag run
///       (44868070949, job 136736814346) lost its self-hosted runner
///       `fa-m5-1` mid-`flutter build ios`; GitHub concluded the JOB
///       `failure` but froze the mid-flight step — and every trailing
///       step — at `conclusion: null` (nothing ever reported), so a
///       `cancelled`-step-only detector was blind to it and the release
///       train sat red until a manual full rerun. gh-2674 pinned the
///       same frozen-steps kill through the gh CLI's serialization: the
///       v1.0.849 tag run (47757423070, job 146425249431) froze its
///       unconcluded steps as the EMPTY STRING in `gh run view --json
///       jobs` — the exact document the watchdog fetches — so the
///       `null`-only clause was blind there too; `""` folds into the
///       same unconcluded clause (a concluded step is never literally
///       `""`). The trip guard stays
///       "NO `failed` step": a real test failure ends with a failed step
///       (runner death AFTER a real red freezes only the trailing
///       steps), and a fresh allocation cannot fix a defect — a skip, or a
///       clean/empty job; the script is network-free (jobs JSON in,
///       `trip=<bool>` out),
///  AC3  the trip step runs the repo script, which requires the file to
///       be present BEFORE the trip step — an unconditional pinned
///       checkout precedes it (the exit-127 lesson: runs
///       38696670029/38696668627 had the check run with no checkout),
///  AC4  the tag arm retriggers with a FRESH allocation by dispatching
///       ci.yml on the tag ref (`gh workflow run ci.yml --ref <tag>`;
///       GITHUB_TOKEN may trigger workflow_dispatch — 2022-09-08
///       changelog; release-pending never blocks dispatch arms and
///       release-dedupe is false for non-release events, so the dispatch
///       re-runs the full gate on the tag's exact tree), guarded to fire
///       ONCE per tag (a prior workflow_dispatch run for the tag ref
///       suppresses re-firing — the loop-guard rule; gh-2675: the count
///       is verdict-aware — a CANCELLED dispatch run, which the machine
///       loop produces on every no-PR ref (tags never have PRs), is not
///       a prior retrigger),
///  AC5  the retrigger needs `actions: write` on the job,
///  RG   the regression guard: the trip decision is fixture-self-tested
///       by scripts/watchdog_trip_selftest.sh (PATH-stubbed, no network,
///       the release-dedupe #1100 pattern) and the static gate runs the
///       self-test so the script cannot rot silently before the next
///       red tag.
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

List<YamlMap> _jobSteps(YamlMap jobs, String name) =>
    (((jobs[name] as YamlMap)['steps'] as YamlList).map(
      (s) => s as YamlMap,
    )).toList();

void main() {
  final ciText = read('.github/workflows/ci.yml');
  final ci = loadYaml(ciText) as YamlMap;
  final jobs = ci['jobs'] as YamlMap;
  final watchdog = jobs['watchdog'] as YamlMap?;

  group('AC1 — the watchdog covers the release path (v* tag pushes)', () {
    test('watchdog exists and its if runs on tag pushes', () {
      expect(
        watchdog,
        isNotNull,
        reason: 'gh-2290: the watchdog job must exist',
      );
      final condition = watchdog!['if'].toString();
      expect(
        condition,
        contains("github.event_name == 'pull_request'"),
        reason: 'the same-repo PR arm stays as-is (empty-commit retrigger)',
      );
      expect(
        condition,
        matches(RegExp(r"github\.event_name == 'push'")),
        reason:
            'gh-1537 retired main-push CI; v* tag pushes are the ONLY '
            'push arm left and they are the release gate — the watchdog '
            'must run there too',
      );
      expect(
        condition,
        contains('startsWith(github.ref'),
        reason:
            'the push arm must be scoped to v* tags only, never broad '
            'pushes',
      );
      expect(
        condition,
        contains('always()'),
        reason: 'the watchdog must evaluate even when legs fail',
      );
    });

    test('watchdog still waits for the long legs before scanning', () {
      // The watchdog must keep the longest legs in `needs` or it fires
      // before they settle and its one-shot retrigger lands early.
      final needs = watchdog!['needs'];
      final names = needs is YamlList
          ? needs.map((n) => n.toString()).toSet()
          : <String>{needs.toString()};
      expect(
        names,
        containsAll(<String>['pty-integration-linux', 'pty-visual']),
        reason:
            'the gh-2290 kill mode IS the pty leg — it must be in '
            'needs or the watchdog fires before it settles',
      );
    });

    test('watchdog waits for the release-asset producers before scanning', () {
      // gh-2455: the v1.0.788 tag run (46024478783) hung the arm64 macOS
      // binaries leg in its checkout `git fetch` for 44 min; the
      // `timeout-minutes: 45` kill landed at 16:41:02Z — 56 minutes AFTER
      // the watchdog had settled (15:45:21Z, job 140603114709), because
      // `binaries` was not in its `needs`. The watchdog scanned a jobs
      // document where the arm64 leg was still `conclusion: null`
      // (in-flight legs are filtered out of the kill signature), tripped
      // nothing, and the gh-2290 tag-arm retrigger never fired: the train
      // sat red (no fa-macos-arm64.tar.gz → gh-1832 refused to sign,
      // pin_release refused to move vpinned) until a manual rerun. The
      // three producer legs of the gh-1832 required-asset set — binaries
      // (fa-linux-*/fa-windows-*/fa-macos-*), web-spa (fa-web-spa.zip),
      // build-extension (fa-extension.zip) — MUST all be in `needs`, or
      // a degraded-runner kill on any of them lands after the scan and
      // never gets its one-shot retrigger (the exact warning the
      // workflow's own needs-comment carries).
      final needs = watchdog!['needs'];
      final names = needs is YamlList
          ? needs.map((n) => n.toString()).toSet()
          : <String>{needs.toString()};
      expect(
        names,
        containsAll(<String>['binaries', 'web-spa', 'build-extension']),
        reason:
            'the release-train asset producers must be in needs or the '
            'watchdog settles before they even start — the gh-2455 kill '
            'mode (arm64 binaries timeout at 16:41, watchdog settled '
            '15:45, trip never evaluated against the kill)',
      );
    });

    test('watchdog waits for the self-hosted build legs before scanning', () {
      // gh-2538 review lap: `build-ios`/`build-macos` are the canonical
      // degraded-runner victims (gh-2358 = fa-m5-1 death mid-`flutter
      // build ios`, gh-2538 = fa-m5-3 death before the first step
      // report of the same leg) and they take the longest of any leg —
      // but neither was in the watchdog `needs`, so a death landing in
      // the tail of the gate window settles after the scan and never
      // gets its one-shot retrigger (the exact gh-2455 shape on the
      // legs that die the most). v1.0.804 (46300261254) got lucky:
      // build-ios died at 19:44:00Z, the scan ran at 20:07:18Z — 23
      // minutes of slack that exist only because the gate is slower
      // than the builds. Both legs MUST be in `needs`. On the
      // tag/dispatch arms the legs always run, so the ride-along is
      // the point; on the PR arm they run only for app/shared
      // diffs (release-pending stays `true` off the schedule arm;
      // dedupe is false off release), so those PRs pay the build wait
      // before the scan — scripts/docs-only PRs see them skipped, and
      // skipped needs satisfy the watchdog the same way the gh-2455
      // producers do.
      final needs = watchdog!['needs'];
      final names = needs is YamlList
          ? needs.map((n) => n.toString()).toSet()
          : <String>{needs.toString()};
      expect(
        names,
        containsAll(<String>['build-ios', 'build-macos']),
        reason:
            'the self-hosted build legs are the legs that actually die '
            '(gh-2358, gh-2538) — if one dies after the watchdog '
            'settles, the trip decision never evaluates against the '
            'kill and the release train sits red until a manual rerun',
      );
    });

    test('the ride-along comment states the TRUE PR-arm skip mechanism '
        '(gh-2538 review lap)', () {
      // The gh-2538 review lap found the ride-along justification
      // claiming "release-pending is false off the tag/dispatch arms"
      // — factually wrong: `release-pending` initializes pending=true
      // and only the schedule arm's empty-tick branch ever sets it
      // false (ci.yml release-pending job), so pending is `true` on PR
      // arms. On the PR arm the build legs skip hinges on the PATH
      // CLASSIFIER, not release-pending: their `if` is
      // `(changes.app || changes.shared) && pending && !dedupe`, and
      // app=true for any PR whose diff selects the fast-gate flutter
      // stage (flutter_app/** and packages/**). So for app-touching
      // PRs the legs RUN on the PR arm and the watchdog waits for both
      // self-hosted builds before scanning; scripts/docs-only PRs see
      // them skipped and pay nothing. This repo's ci.yml comments are
      // doctrine — a false invariant here misleads the next editor the
      // same way a wrong `if` would. The comment must not carry the
      // false claim and must state the true mechanism.
      final rideAlongComment = ciText
          .split('\n')
          .take(
            ciText
                .split('\n')
                .indexWhere((l) => l.contains('needs: [changes, static')),
          )
          .toList()
          .reversed
          .take(16)
          .toList()
          .reversed
          .join('\n');
      expect(
        rideAlongComment,
        isNot(contains('release-pending is false off the tag/dispatch arms')),
        reason:
            'the false invariant "release-pending is false off the '
            'tag/dispatch arms" contradicts the workflow itself '
            '(pending is `true` on every non-schedule arm, PRs '
            'included) — comment doctrine must match the mechanism',
      );
      expect(
        rideAlongComment,
        contains('pending stays `true` on PR arms'),
        reason:
            'the corrected mechanism statement must name the real '
            'gating: on the PR arm the legs run only for app/shared '
            'diffs (pending is true off schedule, dedupe is false off '
            'release), so those PRs pay the build wait in the watchdog '
            'needs; scripts/docs-only PRs see them skipped',
      );
    });
  });

  group('AC6 — the watchdog covers the SM validation dispatch arm '
      '(gh-2768)', () {
    test('watchdog arms on workflow_dispatch validation runs of a PR head', () {
      // The 2026-09 machine-loop redesign (gh-1537, the ci.yml `on:` block)
      // made a workflow_dispatch on the PR head the SINGLE pre-merge gate:
      // pushes fire no CI and pull_request events never reach this
      // workflow any more, so the watchdog's PR arm is dead code and the
      // tag arm covers only release pushes. Live repro: the pr-2768
      // validation dispatch (run 49359735822, workflow_dispatch on
      // dependabot/github_actions/github-actions-40ff5f2969) lost its
      // self-hosted runner mid-`flutter build ios` — the gh-2358 signature
      // (job `failure`, mid-flight + trailing steps frozen at `null`, no
      // `failed` step); scripts/watchdog_trip_check.sh trips `true` on
      // that exact jobs document, yet the watchdog job stayed `skipped`
      // because the `if` never arms on workflow_dispatch. The quality
      // gate reddened on the platform class, the SM stamped every
      // required context red, and the PR sat red with no self-heal.
      final condition = watchdog!['if'].toString();
      expect(
        condition,
        contains("github.event_name == 'workflow_dispatch'"),
        reason:
            'the validation dispatch IS the pre-merge gate — a degraded-'
            'runner kill on it must get the same one-shot retrigger the '
            'tag arm already has',
      );
      expect(
        condition,
        contains("github.ref != 'refs/heads/main'"),
        reason:
            'main dispatches are the release arm (releaseDryRun/'
            'releaseDispatch, gh-1172) — the tag push arm already covers '
            'the release gate and a main-dispatch retrigger would fire a '
            'full gate on main; scope the new arm to PR-head/dev refs',
      );
      expect(
        condition,
        contains("!startsWith(github.ref, 'refs/tags/v')"),
        reason:
            'a tag ref under dispatch is release flow — the push arm '
            'already covers it; excluding tags here keeps exactly one '
            'watchdog per gate',
      );
      expect(
        condition,
        contains('always()'),
        reason:
            'the dispatch arm must keep the always() verdict — the '
            'watchdog evaluates precisely when legs fail',
      );
      expect(
        condition,
        contains('!cancelled()'),
        reason:
            'polite workflow cancellation (SM priority / dead-branch cancel) '
            'cancels mid-flight legs with the same step shape as a runner '
            'kill — without !cancelled() the watchdog wakes inside a '
            'cancelled run and respawns ci.yml in an infinite loop',
      );
    });

    test('the dispatch arm has a one-shot retrigger remedy scoped per head '
        'SHA', () {
      // The remedy steps are event-scoped: the empty-commit push rides
      // `pull_request` (dead but kept, AC1) and the tag retrigger rides
      // `push` + v* tags (gh-2290). The dispatch arm needs its OWN remedy
      // step: `gh workflow run ci.yml --ref <branch>` — a fresh runner
      // allocation on the exact PR-head tree, never `gh run rerun` (a
      // rerun reallocates into the same degraded pool, issue #194). The
      // tag arm's per-ref loop guard cannot work here — a PR branch
      // legitimately accumulates validation dispatches — so the one-shot
      // budget is counted per HEAD SHA: prior non-cancelled
      // workflow_dispatch runs of this workflow on this ref whose
      // headSha == the triggering run's GITHUB_SHA. The triggering run
      // itself counts (gh-2675 verdict-awareness: a cancelled run is
      // never a verdict), so the first kill fires one retrigger; if the
      // retrigger dies the same way the count reaches 2 and the chain
      // stops.
      final steps = ((watchdog!['steps'] as YamlList).map(
        (s) => s as YamlMap,
      )).toList();
      final remedies = steps
          .where(
            (s) => (s['if']?.toString() ?? '').contains(
              "github.event_name == 'workflow_dispatch'",
            ),
          )
          .toList();
      expect(
        remedies,
        isNotEmpty,
        reason:
            'arming the watchdog on the dispatch arm without a '
            'dispatch-scoped remedy step scans, trips — and does '
            'nothing',
      );
      final remedy = remedies.first;
      expect(
        (remedy['if'] as String).contains("steps.trip.outputs.trip"),
        isTrue,
        reason: 'the remedy fires only off the trip decision',
      );
      final script = (remedy['run'] as String?) ?? '';
      expect(
        script,
        contains('gh workflow run ci.yml'),
        reason:
            'a fresh allocation is a fresh dispatch of the gate on the '
            'same ref (gh-2290 remedy shape)',
      );
      expect(
        script,
        contains('headSha'),
        reason:
            'the loop guard must count prior runs PER HEAD SHA — a '
            'per-ref guard would see the PR branch prior validation '
            'runs and never fire',
      );
      final env = remedy['env'] ?? YamlMap();
      expect(
        env['HEAD_SHA'].toString(),
        contains('github.sha'),
        reason:
            'the guard anchors on the TRIGGERING run’s head sha '
            '(github.sha), not the branch tip at remedy time — a '
            'mid-run push must not dodge or void the budget',
      );
      expect(
        script,
        contains('--state open'),
        reason:
            'a closed or merged PR branch must never self-retrigger a '
            'validation gate (ai/gh-2792 50x respawn incident)',
      );
      expect(
        script,
        contains('total'),
        reason:
            'counting only non-cancelled runs lets repeated polite cancels '
            'bypass prior > 1 forever; a hard total ceiling caps runaway loops',
      );
    });
  });

  group('AC2 — the trip decision is a network-free repo script', () {
    test('scripts/watchdog_trip_check.sh exists and contracts trip=<bool>', () {
      final script = File('scripts/watchdog_trip_check.sh');
      expect(
        script.existsSync(),
        isTrue,
        reason:
            'the trip decision must live in a repo script so fixtures '
            'can exercise it (#1100 pattern)',
      );
      final text = script.readAsStringSync();
      expect(
        text,
        contains('trip='),
        reason: 'the output contract is exactly one trip=<bool> line',
      );
    });

    test('trips on the gh-2290 kill mode: cancelled job, cancelled step, '
        'trailing evidence steps', () {
      final out = _runScript(
        _jobsJson([
          _job('PTY/CLI integration (linux, shard 2/3)', 'cancelled', [
            _step(
              'dart test --tags integration (linux, shard 2/3)',
              'cancelled',
            ),
            _step('junit durations (shard 2)', 'skipped'),
            _step('Retry coverage upload (gh-1412)', 'skipped'),
            _step('Post Native-assets hook cache', 'skipped'),
          ]),
        ]),
      );
      expect(
        out.trip,
        isTrue,
        reason:
            'the REAL kill shape (hung shards 134588877581/'
            '134566192421): a job-level timeout kill lands as '
            'conclusion=cancelled with the mid-flight step cancelled and '
            'the if:always() evidence steps skipped — the watchdog MUST '
            'see it',
      );
    });

    test('trips on the classic kill mode: failed job, cut step, no failed '
        'step', () {
      final out = _runScript(
        _jobsJson([
          _job('Core tests (shard 3/4)', 'failure', [
            _step('dart test (core shard 3)', 'cancelled'),
          ]),
        ]),
      );
      expect(
        out.trip,
        isTrue,
        reason:
            "the original detector's shape: a job-level timeout the "
            'runner reports as failure with a cut mid-flight step and '
            'nothing genuinely failed',
      );
    });

    test('trips on the gh-2358 runner-death mode: failed job, UNCONCLUDED '
        '(null) mid-flight step', () {
      final out = _runScript(
        _jobsJson([
          _jobRaw('Build iOS (debug, unsigned)', 'failure', [
            '{"name": "Restore vendored WasmRun iOS framework", "conclusion": "success"}',
            '{"name": "flutter build ios (debug, unsigned)", "conclusion": null}',
            '{"name": "Post Run ./.github/actions/flutter-pub-get", "conclusion": null}',
            '{"name": "Post Cache CocoaPods (iOS)", "conclusion": null}',
          ]),
        ]),
      );
      expect(
        out.trip,
        isTrue,
        reason:
            'gh-2358 (v1.0.759 tag run 44868070949, job 136736814346): '
            'the self-hosted fa-m5-1 runner lost communication ~11 min '
            'into `flutter build ios (debug, unsigned)`; the jobs API '
            'froze that step — and every trailing step — at conclusion '
            '`null` while the JOB concluded `failure` (the check-run '
            'annotation: "The self-hosted runner lost communication '
            'with the server"). A mid-flight cut with no failed step is '
            'a degraded-runner kill whether GitHub concluded the cancel '
            '(`cancelled`) or nothing ever concluded (`null`) — the '
            'watchdog must dispatch the fresh-allocation retrigger',
      );
    });

    test('trips on the runner-death mode under the cancelled conclusion '
        'too', () {
      final out = _runScript(
        _jobsJson([
          _jobRaw('Build iOS (debug, unsigned)', 'cancelled', [
            '{"name": "flutter build ios (debug, unsigned)", "conclusion": null}',
            '{"name": "Post Cache CocoaPods (iOS)", "conclusion": null}',
          ]),
        ]),
      );
      expect(
        out.trip,
        isTrue,
        reason:
            'a run-level cancel racing the lost heartbeat can land the '
            'same frozen-steps shape under job conclusion `cancelled` — '
            'still a mid-flight cut, still no failed step',
      );
    });

    test('trips on the gh-2674 kill mode: unconcluded steps as gh-CLI '
        'empty-string conclusions', () {
      final out = _runScript(
        _jobsJson([
          _job('Hostile ambient env', 'cancelled', [
            _step('Set up job', 'success'),
            _step('Run actions/checkout', 'success'),
            _step('dart test under hostile ambient env', ''),
            _step('Post Native-assets hook cache', ''),
            _step('Post Run actions/checkout', ''),
          ]),
        ]),
      );
      expect(
        out.trip,
        isTrue,
        reason:
            'gh-2674 (v1.0.849 tag run 47757423070, job 146425249431): '
            'the Hostile ambient env job was killed mid-`dart test` at '
            '20:00 wall (degraded allocation; zero failed steps, log '
            'blob never uploaded) and the mid-flight + post steps froze '
            'UNCONCLUDED — which `gh run view --json jobs` (the exact '
            'document the ci.yml watchdog fetches) serializes as the '
            'EMPTY STRING, not JSON null (the raw API returns null for '
            'the same steps: 0 matches gh-CLI vs 1 match raw-API with '
            'the pre-gh-2674 filter). The pre-gh-2674 predicate matched '
            'nothing, tripped false, and the one-shot tag self-heal '
            'never dispatched — Quality gate failed on the cancelled '
            'leg and the vpinned marker failed downstream. A concluded '
            'step is never literally "", so "" is always the gh-CLI '
            'projection of an unconcluded step and must trip like its '
            'null twin',
      );
    });

    test('does NOT trip on a real red whose trailing steps froze at '
        'gh-CLI empty strings (FC5: the widening must not hide a failed '
        'step)', () {
      final out = _runScript(
        _jobsJson([
          _job('Core tests (shard 1/4)', 'failure', [
            _step('dart test', 'failure'),
            _step('junit durations', ''),
            _step('Post cache', ''),
          ]),
        ]),
      );
      expect(
        out.trip,
        isFalse,
        reason:
            'the gh-2674 empty-string widening folds "" into the '
            'unconcluded-step clause; the FC4 real-red guarantee must '
            'hold under the same serialization — a failed step is a '
            'defect a fresh runner allocation cannot fix',
      );
    });

    test('trips on the gh-2538 zero-step death mode: failed job, EMPTY '
        'steps array (death before any step was reported)', () {
      final out = _runScript(
        _jobsJson([_jobRaw('Build iOS (debug, unsigned)', 'failure', [])]),
      );
      expect(
        out.trip,
        isTrue,
        reason:
            'gh-2538 (v1.0.804 tag run 46300261254, job 141464338833): '
            'the self-hosted fa-m5-3 runner died BEFORE any step record '
            'reached the service — the job ran 10m02s, concluded '
            '`failure` with a zero-length steps array, and never '
            'uploaded a log (BlobNotFound). The gh-2358 frozen-`null` '
            'signature requires at least one step row; `any()` over an '
            'empty array is false, so the watchdog scanned this exact '
            'JSON, tripped false, and the release train sat red until a '
            'manual rerun. A `failure` conclusion over zero steps can '
            'only be a death (a real red ends with a failed step; a '
            'run-level cancel lands `cancelled`) — the watchdog must '
            'dispatch the fresh-allocation retrigger',
      );
    });

    test('does NOT trip on a zero-step job under the cancelled '
        'conclusion (queued never-started, FC2c twin)', () {
      final out = _runScript(
        _jobsJson([_jobRaw('Binaries smoke gate', 'cancelled', [])]),
      );
      expect(
        out.trip,
        isFalse,
        reason:
            'the zero-step widening (gh-2538) must stay bound to the '
            '`failure` conclusion: a run-level cancel reaching a queued '
            'never-started job lands `cancelled` with an empty steps '
            'array — no runner was ever allocated, so there is nothing '
            'a fresh allocation would fix',
      );
    });

    test('does NOT trip when the runner died after a REAL test failure '
        '(failed step + frozen trailing nulls)', () {
      final out = _runScript(
        _jobsJson([
          _jobRaw('Core tests (shard 1/4)', 'failure', [
            '{"name": "dart test (core shard 1)", "conclusion": "failure"}',
            '{"name": "junit durations (shard 1)", "conclusion": null}',
            '{"name": "Post Native-assets hook cache", "conclusion": null}',
          ]),
        ]),
      );
      expect(
        out.trip,
        isFalse,
        reason:
            'the red dart test step FAILED before the box vanished; the '
            'frozen `null` tail is the always() evidence steps that '
            'never reported — a fresh runner allocation cannot fix a '
            'genuine red, so the no-failed-step guard must dominate',
      );
    });

    test('does NOT trip on a real test failure (a step FAILED)', () {
      final out = _runScript(
        _jobsJson([
          _job('Core tests (shard 0/4)', 'failure', [
            _step('dart test (core shard 0)', 'failure'),
            _step('junit durations (shard 0)', 'success'),
          ]),
        ]),
      );
      expect(
        out.trip,
        isFalse,
        reason:
            'a genuine red must never be retrigged — a fresh runner '
            'allocation cannot fix a product/test defect. In these '
            'shards the red dart test step FAILED and the if:always() '
            'evidence steps trail with success, so the LAST step is '
            'success — the failed step, not the last step, is the '
            'signal',
      );
    });

    test('does NOT trip on success, skipped, or empty jobs', () {
      final out = _runScript(
        _jobsJson([
          _job('Static gates', 'success', [_step('analyze', 'success')]),
          _job('Golden suite (macOS baselines)', 'skipped', null),
          _job('Binaries smoke gate', 'cancelled', null),
        ]),
      );
      expect(
        out.trip,
        isFalse,
        reason:
            'green/skipped legs and cancelled jobs without a '
            'cancelled step (run-level cancels of never-started jobs) '
            'are not degraded-runner timeouts',
      );
    });

    test('does NOT trip when there is nothing red', () {
      final out = _runScript('{"jobs": []}');
      expect(out.trip, isFalse);
    });

    test('trips on a continue-on-error PRODUCER timeout kill '
        '(web-spa / build-extension ride in needs)', () {
      final out = _runScript(
        _jobsJson([
          _job('Build Chrome extension (release)', 'cancelled', [
            _step('Run actions/checkout', 'cancelled'),
            _step('Build extension zip', 'skipped'),
            _step('Upload extension to the release', 'skipped'),
          ]),
        ]),
      );
      expect(
        out.trip,
        isTrue,
        reason:
            'gh-2455 review (thread on ci.yml:4287): build-extension '
            '(ci.yml:5023) and web-spa (ci.yml:4897) carry job-level '
            'continue-on-error: true and now ride in the watchdog '
            '`needs`. A `timeout-minutes` kill is a CANCELLATION, not a '
            'failure — the runner masks only Failed→Succeeded '
            '(ApplyContinueOnError, ExecutionContext.cs:1424: `if '
            '(Result != TaskResult.Failed) return;`) — so the kill lands '
            '`cancelled` like every other gh-2290 kill and MUST trip; '
            'fa-extension.zip is a gh-1832 REQUIRED asset',
      );
    });

    test('does NOT trip on the REAL continue-on-error producer red '
        '(v1.0.754 run 461282156 shape)', () {
      final out = _runScript(
        _jobsJson([
          _job('Build web SPA bundle', 'failure', [
            _step('Build web (release, Pages base)', 'success'),
            _step('Upload bundle to GitHub Release', 'failure'),
            _step('Flag missing bundle in step summary', 'success'),
          ]),
        ]),
      );
      expect(
        out.trip,
        isFalse,
        reason:
            'job-level continue-on-error does NOT mask the jobs-API '
            'conclusion: tag run 461282156 landed BOTH producers (jobs '
            '135885361844/135885361973) as raw `failure` on real upload '
            'failures. A genuine red never trips — and the raw '
            'conclusion is the empirical counterproof to the '
            'masked-kill worry: a masked-to-success landing does not '
            'exist in the jobs document the watchdog scans',
      );
    });

    test('does NOT trip on a success conclusion with an anomalous '
        'cancelled step (masked-kill hypothetical)', () {
      final out = _runScript(
        _jobsJson([
          _job('Build web SPA bundle', 'success', [
            _step('Run actions/checkout', 'success'),
            _step('Build web (release, Pages base)', 'cancelled'),
            _step(
              'Package fa-web-spa.zip (relative base + AC3 guard)',
              'skipped',
            ),
          ]),
        ]),
      );
      expect(
        out.trip,
        isFalse,
        reason:
            'a success conclusion is never a degraded-runner kill: the '
            'one-shot retrigger is for dead runners, not healthy legs, '
            'and widening the signature to success+cut-step would burn '
            'the one retrigger per tag on a false alarm. A success leg '
            'that silently dropped its asset strands loudly at the '
            'gh-1832 required-assets gate by design',
      );
    });
  });

  group('AC3 — the trip step runs the repo script (file present first)', () {
    test('an unconditional pinned checkout precedes the trip step', () {
      final steps = _jobSteps(jobs, 'watchdog');
      final checkoutIndex = steps.indexWhere(
        (s) => (s['uses']?.toString() ?? '').startsWith('actions/checkout'),
      );
      final tripIndex = steps.indexWhere(
        (s) => (s['run']?.toString() ?? '').contains(
          'scripts/watchdog_trip_check',
        ),
      );
      expect(
        tripIndex,
        greaterThanOrEqualTo(0),
        reason: 'the trip step must invoke the repo script',
      );
      expect(
        checkoutIndex,
        greaterThanOrEqualTo(0),
        reason:
            'a hosted runner workspace has no scripts/ — the exit-127 '
            'class (runs 38696670029/38696668627)',
      );
      expect(
        checkoutIndex,
        lessThan(tripIndex),
        reason:
            'the script must be checked out BEFORE the trip step runs '
            'it',
      );
      final checkout = steps[checkoutIndex];
      expect(
        checkout.containsKey('if'),
        isFalse,
        reason:
            'the checkout must be UNCONDITIONAL — every arm that can '
            'run the trip step needs the file (a skipped pre-check would '
            'empty the trip output)',
      );
    });

    test('the trip step invokes watchdog_trip_check.sh EXACTLY once '
        '(one trip= line in GITHUB_OUTPUT)', () {
      final steps = _jobSteps(jobs, 'watchdog');
      final tripStep = steps
          .where(
            (s) => (s['run']?.toString() ?? '').contains(
              'scripts/watchdog_trip_check',
            ),
          )
          .single;
      final run = tripStep['run'].toString();
      final invocations = RegExp(
        r'bash scripts/watchdog_trip_check\.sh',
      ).allMatches(run).length;
      expect(
        invocations,
        1,
        reason:
            'each invocation appends one trip=<bool> line to '
            'GITHUB_OUTPUT (the RG3 contract in '
            'scripts/watchdog_trip_selftest.sh) — a duplicated '
            'invocation lands TWO trip= lines in one output file and '
            'doubles the ::notice:: diagnostics in every watchdog log '
            '(review PRRT_kwDOTXdlLc644EjI). The script is pure — same '
            'input file, no network, no state — so a second run cannot '
            'change the verdict; there is no retry semantics to preserve',
      );
    });
  });

  group('gh-2606 — the jobs fetch survives transient GitHub API errors', () {
    // The v1.0.825 tag run 47160488050: the trip step's single
    // `gh run view --json jobs` fetch hit a transient `HTTP 502: Server
    // Error`, `bash -e` killed the step on the spot, and the watchdog —
    // the release gate's ONLY self-heal — reddened the run itself with
    // zero genuine reds (55 success / 13 skipped / 1 failure = the
    // watchdog). The same 502 class already bit this repo once (gh-1086,
    // step-timings leg) and got the 3-attempt/10s retry there; the
    // watchdog fetch never did.
    test('the trip step retries the jobs fetch instead of dying on the '
        'first 502', () {
      final steps = _jobSteps(jobs, 'watchdog');
      final tripStep = steps
          .where(
            (s) => (s['run']?.toString() ?? '').contains(
              'scripts/watchdog_trip_check',
            ),
          )
          .single;
      final run = tripStep['run'].toString();

      // A bounded retry loop wraps the fetch (the gh-1086/step-timings
      // pattern), not an unguarded one-shot call.
      final loop = RegExp(r'for attempt in [123]');
      final loopMatch = loop.firstMatch(run);
      expect(
        loopMatch,
        isNotNull,
        reason:
            'the jobs fetch must sit in a bounded retry loop — a '
            'transient 502 from the GitHub API killed the whole '
            'watchdog on run 47160488050 (gh-2606) and with it the '
            'release gate self-heal',
      );

      // The fetch command itself is INSIDE the loop (after `for`, before
      // the loop's `done`), so a failed attempt retries rather than
      // falling through to `set -e`.
      final fetch = run.indexOf('gh run view');
      expect(
        fetch,
        greaterThan(loopMatch!.start),
        reason: 'the gh run view fetch must be inside the retry loop',
      );
      final loopEnd = run.indexOf('done', loopMatch.start);
      expect(
        loopEnd,
        greaterThan(fetch),
        reason:
            'the fetch must complete inside the loop body — a fetch '
            'after `done` would run exactly once and retry nothing',
      );

      // Bounded: a persistent API outage still reds the step loudly
      // (same semantics as the step-timings retry) instead of hanging or
      // silently skipping the self-heal.
      expect(
        run,
        contains('sleep 10'),
        reason:
            'the repo-standard 10s backoff between attempts '
            '(gh-1086 pattern)',
      );
      expect(
        run,
        contains('::error::'),
        reason:
            'after the last attempt the step must fail LOUDLY — a '
            'persistent API outage is a real red, not a silent '
            'no-retrigger',
      );

      // The trip script still runs exactly once, AFTER a successful
      // fetch (AC3 pins the count; this pins the order).
      final trip = run.indexOf('bash scripts/watchdog_trip_check.sh');
      expect(
        trip,
        greaterThan(loopEnd),
        reason:
            'the trip decision must consume the FETCHED document — it '
            'cannot run before the retry loop resolved the file',
      );
    });
  });

  group('AC4 — the tag arm retriggers once via a dispatch on the tag', () {
    test('a tag retrigger step dispatches ci.yml on the tag ref', () {
      final steps = _jobSteps(jobs, 'watchdog');
      final tagStep = steps
          .where(
            (s) =>
                (s['run']?.toString() ?? '').contains('gh workflow run') &&
                (s['if']?.toString() ?? '').contains(
                  "github.event_name == 'push'",
                ),
          )
          .toList();
      expect(
        tagStep,
        hasLength(1),
        reason:
            'gh-2290: the tag arm needs its own retrigger — tags '
            'cannot take an empty-commit push (moving a v* tag would '
            're-trigger the release flow). Scoped to the push arm: '
            'gh-2768 added a second, workflow_dispatch-scoped remedy '
            'for the SM validation gate',
      );
      final run = tagStep.single['run'].toString();
      expect(
        run,
        contains('gh workflow run ci.yml'),
        reason: 'the dispatch must re-run THIS workflow',
      );
    });

    test('the tag retrigger is one-shot per tag (loop guard)', () {
      final steps = _jobSteps(jobs, 'watchdog');
      final tagStep = steps
          .where(
            (s) =>
                (s['run']?.toString() ?? '').contains('gh workflow run') &&
                (s['if']?.toString() ?? '').contains(
                  "github.event_name == 'push'",
                ),
          )
          .single;
      final run = tagStep['run'].toString();
      expect(
        run,
        contains('--event workflow_dispatch'),
        reason:
            'the one-shot guard looks for a PRIOR dispatch run on the '
            'tag ref — without it a stuck-pool day re-fires a dispatch '
            'chain (the watchdog doctrine: ONE retrigger max)',
      );
      expect(
        run,
        contains('select(.conclusion != "cancelled")'),
        reason:
            'gh-2675: a CANCELLED dispatch run is never a verdict (the '
            'machine loop cancelled the v1.0.849 retrigger, run '
            '4770455597, two minutes in — a tag ref has no open PR). '
            'Counting it would poison every future retrigger of the '
            'tag; an in-flight one (conclusion null) still counts, '
            'so a live retrigger is never double-fired. The filter MUST '
            'use the API spelling `cancelled` (double L — ci.yml:6273, '
            'watchdog_trip_check.sh, daily_publish_report.sh); a '
            'single-L filter matches every real conclusion and the '
            'guard silently stops working',
      );
    });

    test('gh-2675: the guard counts BEHAVIORALLY — run the actual jq program '
        'from ci.yml against a fixture (the string assertion alone passed '
        'green while the single-L spelling made the filter a no-op)', () {
      final steps = _jobSteps(jobs, 'watchdog');
      final tagStep = steps
          .where(
            (s) =>
                (s['run']?.toString() ?? '').contains('gh workflow run') &&
                (s['if']?.toString() ?? '').contains(
                  "github.event_name == 'push'",
                ),
          )
          .single;
      final run = tagStep['run'].toString();
      final match = RegExp("--jq '([^']+)'").firstMatch(run);
      expect(
        match,
        isNotNull,
        reason: 'the one-shot guard must carry a jq program',
      );
      final program = match!.group(1)!;
      // The v1.0.849 census shape: one factory-cancelled dispatch, one
      // in-flight dispatch, one concluded-green dispatch, one
      // concluded-red dispatch. A verdict-aware count is 3 (the
      // cancelled one is not a verdict); the broken single-L filter
      // counted 4 and suppressed the retrigger forever.
      final fixture =
          File(
            '${Directory.systemTemp.path}/gh2675_watchdog_guard_fixture.json',
          )..writeAsStringSync(
            '[{"conclusion":"cancelled"},{"conclusion":null},'
            '{"conclusion":"success"},{"conclusion":"failure"}]',
          );
      try {
        final result = Process.runSync('jq', ['-r', program, fixture.path]);
        expect(
          result.exitCode,
          0,
          reason: 'the jq program from ci.yml must parse: ${result.stderr}',
        );
        expect(
          result.stdout.toString().trim(),
          '3',
          reason:
              'the cancelled dispatch must NOT count; the in-flight '
              '(null conclusion) and both concluded dispatches must',
        );
      } finally {
        fixture.deleteSync();
      }
    });

    test('the PR arm keeps its empty-commit retrigger', () {
      final stepsText = ciText;
      expect(
        stepsText,
        contains('ci: watchdog retrigger (degraded runner pool)'),
        reason: 'the PR-arm remedy is unchanged',
      );
    });
  });

  group('AC5 — permissions', () {
    test('watchdog may dispatch workflows', () {
      final perms = watchdog!['permissions'] as YamlMap;
      expect(
        perms['actions'].toString(),
        contains('write'),
        reason: 'gh workflow run needs actions:write on the job',
      );
    });
  });

  group('RG — the self-test is wired into the static gate', () {
    test('static gates run scripts/watchdog_trip_selftest.sh', () {
      final staticSteps = _jobSteps(jobs, 'static');
      final selftest = staticSteps
          .where(
            (s) => (s['run']?.toString() ?? '').contains(
              'bash scripts/watchdog_trip_selftest.sh',
            ),
          )
          .toList();
      expect(
        selftest,
        hasLength(1),
        reason:
            'the trip decision must be fixture-self-tested in the '
            'static gate (#1100 pattern) so it cannot rot silently '
            'before the next red tag',
      );
    });

    test('the self-test script exists and covers the kill modes', () {
      final text = read('scripts/watchdog_trip_selftest.sh');
      expect(
        text,
        contains('watchdog_trip_check.sh'),
        reason: 'the self-test exercises the real script',
      );
    });
  });
}

// ── fixture plumbing for the behavioral RG asserts ──────────────────

class _TripResult {
  _TripResult(this.trip, this.output);
  final bool trip;
  final String output;
}

_TripResult _runScript(String jobsJson) {
  final tmp = Directory.systemTemp.createTempSync('watchdog_trip_test_');
  addTearDown(() => tmp.deleteSync(recursive: true));
  final file = File('${tmp.path}/jobs.json')..writeAsStringSync(jobsJson);
  final result = Process.runSync('bash', [
    'scripts/watchdog_trip_check.sh',
    file.path,
  ]);
  if (result.exitCode != 0) {
    fail(
      'watchdog_trip_check.sh exited ${result.exitCode}:\n'
      '${result.stdout}\n${result.stderr}',
    );
  }
  final stdout = result.stdout.toString();
  final match = RegExp(
    r'^trip=(true|false)$',
    multiLine: true,
  ).firstMatch(stdout);
  expect(
    match,
    isNotNull,
    reason:
        'the script must print exactly one trip=<bool> line, '
        'got:\n$stdout',
  );
  return _TripResult(match!.group(1) == 'true', stdout);
}

String _jobsJson(List<String> jobJson) => '{"jobs": [${jobJson.join(",")}]}';

String _job(String name, String conclusion, List<String>? steps) {
  final stepsJson = steps == null
      ? '[]'
      : '[${steps.map((s) => s.split('|')).map((p) => '{"name":'
            '"${p.first}", "conclusion": "${p.last}"}').join(',')}]';
  return '{"name": "$name", "conclusion": "$conclusion", '
      '"steps": $stepsJson}';
}

String _step(String name, String conclusion) => '$name|$conclusion';

/// Like [_job] but the steps are given as raw JSON objects, so a frozen
/// (unconcluded) step can be expressed as `"conclusion": null` — the
/// gh-2358 runner-death shape the `name|conclusion` helper cannot emit.
String _jobRaw(String name, String conclusion, List<String> stepJson) =>
    '{"name": "$name", "conclusion": "$conclusion", '
    '"steps": [${stepJson.join(",")}]}';
