// gh-2612 (run 47270068196, v1.0.828) — why the ci.yml `binaries` macOS
// legs must never go back to a raw actions/checkout on the fa-m5 pool.
//
// HISTORY: the v1.0.828 release train red'd because BOTH self-hosted
// macos-m5 matrix legs of the `binaries` job sat in their checkout step
// for ~44m40s with zero output until `timeout-minutes: 45` cancelled
// them: the raw actions/checkout (fetch-depth: 0, filter: blob:none)
// full-history `git fetch` stalled with no stall guard and no retry
// (x64 on fa-m5-1: fetch began 05:52:09, cancelled 06:36:49; arm64 on
// fa-m5-2: fetch began 06:15:54, cancelled 07:00:33). The hosted
// siblings ran the identical fetch in ~4.5 min — pure link roulette on
// the flaky-link fa-m5 pool. The missing fa-macos-*.tar.gz assets then
// fail-closed the train: `Sign release checksums` died at the gh-1832
// required-assets gate and `Advance vpinned marker` at pin_release.sh's
// provenance gate; v1.0.828 stayed a draft.
//
// This is the exact failure class gh-2453 fixed for build-macos.yml's
// build-macos-cli job (run 45945536578: the same 45m checkout death) —
// itself the gh-1644 class (run 38855793382) already fixed for the
// build-macos desktop matrix and the build-mobile iOS legs. The ci.yml
// `binaries` job was simply left on the raw fragile path.
//
//   AC1  the macOS legs run NO raw actions/checkout — the raw checkout
//        step is gated OFF them (`matrix.os != 'macos'`); the
//        un-guarded full-history fetch is banned on this pool.
//   AC2  the job updates the persistent local git mirrors FIRST, via the
//        bootstrapped scripts/update_git_mirror.sh (commit-pinned raw URL
//        with the mirror copy as the no-network fallback — gh-1644/1665
//        bootstrap contract), gated TO the macOS legs.
//   AC3  the checkout clones mirror-seeded (--reference) and BLOBLESS
//        FULL (--filter=blob:none, no --depth): ci.yml gives this job
//        full blobless history so release_lazy_draft.sh →
//        release_notes.sh can fall back to conventional commits since
//        the previous tag (gh-1801/gh-1477) — a --depth=1 checkout would
//        silently degrade the fallback to one commit.
//   AC4  every network git command of the checkout (clone + the detached
//        sha checkout's lazy blob fetches) runs under the gh-1644 stall
//        guard (http.lowSpeedLimit + http.lowSpeedTime) so a wedged
//        transfer aborts in ~60s instead of holding the job to its 45m
//        ceiling.
//   AC5  the clone and the sha checkout are bounded-retried with a
//        ::error on exhaustion (update_git_mirror.sh semantics).
//   AC6  the checkout is detached at $GITHUB_SHA (tag-push and release
//        events; the mirror update ran first, so the sha is present).
//   AC7  ordering: mirror update → mirror checkout → dart pub get →
//        sqlite3 prewarm → dart build cli (the existing sqlite3 guards
//        pin the second half of this chain; the mirror swap must not
//        disturb it).
//   AC8  the workspace move-back loop carries the gh-1600 rework's
//        collision semantics (parity with the build-macos.yml copies).
//   AC9  the hosted windows/linux legs KEEP the raw actions/checkout
//        (no mirror exists there) — full blobless history preserved.
//   AC10 every rm -rf "$CLONE_TARGET" in the checkout is `|| true`
//        tolerated — a bare rm aborts the step under set -e mid-retry
//        (gh-2910 run 53051985509: the arm64 leg died before clone
//        attempt 3 could run).
//   AC11 the clone loop re-selects the target per attempt — a live
//        writer re-populating the primary path falls back to the
//        .checkout sidecar instead of retrying a doomed path (gh-2910).
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const workflowPath = '.github/workflows/ci.yml';
const jobName = 'binaries';
const checkoutStepName = 'Checkout repository from local mirrors';

String read(String path) => File(path).readAsStringSync();

YamlMap jobsOf(String path) => loadYaml(read(path))['jobs'] as YamlMap;

YamlList stepsOf(YamlMap job) => job['steps'] as YamlList;

String scriptOf(Object step) => (step as YamlMap)['run']?.toString() ?? '';

String nameOf(Object step) => (step as YamlMap)['name']?.toString() ?? '';

String ifOf(Object step) => (step as YamlMap)['if']?.toString() ?? '';

String _stripComments(String content) => content
    .split('\n')
    .map((line) {
      final hash = line.indexOf('#');
      return hash == -1 ? line : line.substring(0, hash);
    })
    .join('\n');

String executableScriptOf(Object step) => _stripComments(scriptOf(step));

/// Index of the first step whose `uses:` ends with [actionSuffix].
int stepIndexUsing(YamlMap job, String actionSuffix) {
  final steps = stepsOf(job).toList();
  final i = steps.indexWhere(
    (s) => ((s as YamlMap)['uses']?.toString() ?? '').endsWith(actionSuffix),
  );
  if (i == -1) fail('no binaries step uses <$actionSuffix>');
  return i;
}

/// The single merged, comment-stripped shell of the whole job.
String jobScript(YamlMap job) =>
    stepsOf(job).map((s) => executableScriptOf(s)).join('\n');

/// Index of the first step whose executable script matches [pattern].
int stepIndexMatching(YamlMap job, Pattern pattern) {
  final steps = stepsOf(job).toList();
  final i = steps.indexWhere((s) => executableScriptOf(s).contains(pattern));
  if (i == -1) {
    fail('no binaries step script contains <$pattern>');
  }
  return i;
}

/// Index of the first step NAMED [name].
int stepIndexNamed(YamlMap job, String name) {
  final steps = stepsOf(job).toList();
  final i = steps.indexWhere((s) => nameOf(s) == name);
  if (i == -1) fail('no binaries step named <$name>');
  return i;
}

void main() {
  final jobs = jobsOf(workflowPath);
  final job = jobs[jobName] as YamlMap;
  final script = jobScript(job);

  test('AC1: the macOS legs run NO raw actions/checkout step (gh-2612)', () {
    final raw = stepsOf(job)
        .map((s) => s as YamlMap)
        .toList()
        .indexWhere(
          (s) => ((s)['uses']?.toString() ?? '').startsWith('actions/checkout'),
        );
    expect(raw, isNot(-1), reason: 'hosted legs still need the raw checkout');
    final gate = ifOf(stepsOf(job)[raw]);
    expect(
      gate,
      contains("matrix.os != 'macos'"),
      reason:
          'a raw actions/checkout on the self-hosted macos-m5 pool runs an '
          'un-guarded, un-retried full-history fetch that can hold the leg '
          'until its 45m ceiling (gh-2612, run 47270068196) — it must be '
          'gated off the macOS legs',
    );
  });

  test('AC2: macOS legs update the local git mirrors via the bootstrapped '
      'script first', () {
    final i = stepIndexNamed(job, 'Update local git mirrors');
    final step = stepsOf(job)[i];
    expect(ifOf(step), contains("matrix.os == 'macos'"));
    final updateScript = executableScriptOf(step);
    expect(updateScript, contains('scripts/update_git_mirror.sh'));
    // gh-1644/gh-1665 bootstrap: commit-pinned raw URL, mirror fallback.
    expect(updateScript, contains('raw.githubusercontent.com'));
    expect(updateScript, contains(r'${{ github.sha }}'));
  });

  test('AC3: checkout is mirror-seeded (--reference) and blobless FULL '
      '(--filter=blob:none, no --depth)', () {
    expect(script, contains('--reference'));
    expect(script, contains('--filter=blob:none'));
    // Full history for release_notes.sh's conventional-commits fallback
    // (gh-1801): the clone must not be shallow.
    final checkoutScript = executableScriptOf(
      stepsOf(job)[stepIndexNamed(job, checkoutStepName)],
    );
    expect(
      checkoutScript,
      isNot(contains('--depth')),
      reason:
          'a --depth clone would break release_lazy_draft.sh → '
          'release_notes.sh history fallback (gh-1801 contract)',
    );
    expect(checkoutScript, contains('--no-checkout'));
    // Working tree materialized separately (tip blobs via promisor origin).
    expect(checkoutScript, contains('checkout --detach'));
  });

  test('AC4: stall guard (http.lowSpeedLimit + http.lowSpeedTime) on the '
      'network git commands', () {
    final checkoutScript = executableScriptOf(
      stepsOf(job)[stepIndexNamed(job, checkoutStepName)],
    );
    expect(
      checkoutScript,
      allOf(contains('http.lowSpeedLimit'), contains('http.lowSpeedTime')),
      reason:
          'gh-1644 semantics: an attempt moving <1 KB/s for 60s is dead — '
          'abort and retry instead of holding the step for the 45m ceiling',
    );
  });

  test('AC5: clone and sha checkout are bounded-retried with ::error on '
      'exhaustion', () {
    // Bounded retry loop per network phase (clone + sha checkout):
    // counted attempts, never a silent single attempt (the raw
    // checkout's bug on this pool).
    final boundedLoop = RegExp(
      r'for\s*\(\(?\s*attempt\s*=\s*1\s*;\s*attempt\s*<=[^;]+;',
    );
    final checkoutScript = executableScriptOf(
      stepsOf(job)[stepIndexNamed(job, checkoutStepName)],
    );
    expect(
      boundedLoop.allMatches(checkoutScript).length,
      greaterThanOrEqualTo(2),
      reason:
          'both the mirror-seeded clone and the detached sha checkout need '
          'their own bounded retry loop — a single-attempt git command is '
          'the gh-2612 bug',
    );
    expect(checkoutScript, contains('::error::'));
  });

  test('AC6: checkout detaches at GITHUB_SHA', () {
    final checkoutScript = executableScriptOf(
      stepsOf(job)[stepIndexNamed(job, checkoutStepName)],
    );
    expect(checkoutScript, contains('GITHUB_SHA'));
  });

  test(
    'AC7: ordering mirror update → checkout → pub get → prewarm → build',
    () {
      final update = stepIndexMatching(job, 'update_git_mirror.sh');
      final checkout = stepIndexNamed(job, checkoutStepName);
      final pubGet = stepIndexMatching(job, 'dart pub get');
      final prewarm = stepIndexUsing(job, 'sqlite3-native-assets-prewarm');
      final build = stepIndexMatching(job, 'dart build cli');
      expect(update, lessThan(checkout), reason: 'mirror seeded before clone');
      expect(checkout, lessThan(pubGet), reason: 'clone before pub get');
      expect(
        pubGet,
        lessThan(prewarm),
        reason: 'prewarm reads .dart_tool/package_config.json (gh-2072)',
      );
      expect(prewarm, lessThan(build));
    },
  );

  test('AC8: stub collision parks the stale stub — fresh content wins', () {
    final checkoutScript = executableScriptOf(
      stepsOf(job)[stepIndexNamed(job, checkoutStepName)],
    );
    final collision = checkoutScript.indexOf(
      r'if [ -e "$GITHUB_WORKSPACE/$name" ]',
    );
    expect(
      collision,
      isNot(-1),
      reason: 'the move-back loop collision branch is present',
    );
    final body = checkoutScript.substring(collision);
    final park = body.indexOf(r'mv "$GITHUB_WORKSPACE/$name" "$STALE');
    expect(
      park,
      isNot(-1),
      reason:
          'the stale stub must be parked into the \$STALE sidecar '
          '(gh-1600 semantics) — not left in the workspace while the '
          'fresh entry is dropped and deleted',
    );
    final fresh = body.indexOf(r'mv "$entry" "$GITHUB_WORKSPACE/"');
    expect(
      fresh,
      greaterThan(park),
      reason:
          'the fresh entry must move in AFTER the stub is parked — fresh '
          'content always wins on the collision path (gh-1600 rework)',
    );
    final fallback = body.indexOf('::warning::stub collision on');
    expect(
      fallback,
      greaterThan(fresh),
      reason:
          'the warn-only skip may remain only as the last-resort fallback '
          'when even parking the stub fails (gh-1600 rework)',
    );
  });

  test('AC9: mirror steps are gated TO the macOS legs; hosted legs keep the '
      'raw checkout with full blobless history', () {
    final checkout = stepsOf(job)[stepIndexNamed(job, checkoutStepName)];
    expect(ifOf(checkout), contains("matrix.os == 'macos'"));

    final raw = stepsOf(job)
        .map((s) => s as YamlMap)
        .firstWhere(
          (s) => ((s)['uses']?.toString() ?? '').startsWith('actions/checkout'),
        );
    final with_ = raw['with'] as YamlMap;
    expect(with_['fetch-depth'].toString(), '0');
    expect(with_['filter'].toString(), 'blob:none');
    expect(
      ifOf(raw),
      contains("matrix.os != 'macos'"),
      reason:
          'no mirror exists on the hosted windows/linux runners — they '
          'keep the raw checkout, now scoped OFF the macOS legs',
    );
  });

  test('AC10: every rm -rf "\$CLONE_TARGET" in the checkout is tolerated '
      '(gh-2910)', () {
    final checkoutScript = executableScriptOf(
      stepsOf(job)[stepIndexNamed(job, checkoutStepName)],
    );
    // gh-2910 (run 53051985509, "Build native binaries (self-hosted,
    // macos-m5, macos, arm64, tar)"): a live writer re-populated the
    // workspace between the prune and the clone; the retry loop's bare
    // `rm -rf "$CLONE_TARGET"` hit the moving directory, exited 1, and
    // set -e killed the step BEFORE clone attempt 3 could even start.
    // The step's own gh-1600 invariant is "log-and-prune, never fail
    // the checkout" — every cleanup rm must be tolerated.
    final tolerated = RegExp(r'rm -rf "\$CLONE_TARGET" 2>/dev/null \|\| true');
    final bare = RegExp(r'rm -rf "\$CLONE_TARGET"(?! 2>/dev/null \|\| true)');
    expect(
      tolerated.allMatches(checkoutScript).length,
      greaterThanOrEqualTo(3),
      reason:
          'the sidecar-branch cleanup, the pre-loop cleanup and the '
          'per-attempt cleanup must ALL be tolerated — a bare rm aborts '
          'the whole step under set -euo pipefail exactly when the '
          'retry loop exists to survive (gh-2910 run 53051985509, '
          'attempt 3 never ran)',
    );
    expect(
      bare.allMatches(checkoutScript),
      isEmpty,
      reason:
          'a bare rm -rf "\$CLONE_TARGET" can abort the checkout '
          'step under set -e mid-retry (gh-2910) — every cleanup rm '
          'must carry `2>/dev/null || true`',
    );
  });

  test('AC11: the clone loop re-selects the target when the primary path '
      're-populates (gh-2910)', () {
    final checkoutScript = executableScriptOf(
      stepsOf(job)[stepIndexNamed(job, checkoutStepName)],
    );
    // gh-2910 (run 53051985509): the prune won the race once (the
    // workspace moved to the stale sidecar, mkdir -p recreated it
    // empty) and the concurrent writer re-populated the primary path
    // before the first git clone — all attempts then fail with
    // "destination path already exists and is not an empty directory"
    // no matter how often they retry. Before EACH git clone the loop
    // must re-check the primary path and fall back to the existing
    // $GITHUB_WORKSPACE.checkout sidecar when it is dirty again — the
    // move-back loop after the clone already handles a sidecar
    // CLONE_TARGET (gh-1600 rework).
    final loopAt = checkoutScript.indexOf(r'clone attempt ${attempt}/');
    expect(loopAt, isNot(-1), reason: 'the bounded clone loop is present');
    final body = checkoutScript.substring(loopAt);
    final fallback = body.indexOf(r'CLONE_TARGET="$GITHUB_WORKSPACE.checkout"');
    expect(
      fallback,
      greaterThanOrEqualTo(0),
      reason:
          'the per-attempt dirty-target fallback must re-select the '
          '.checkout sidecar INSIDE the clone loop (gh-2910)',
    );
    final clone = body.indexOf('clone --no-checkout');
    expect(
      fallback,
      lessThan(clone),
      reason:
          'the fallback must run BEFORE the git clone of the same '
          'attempt — a check placed after it is dead code',
    );
  });
}
