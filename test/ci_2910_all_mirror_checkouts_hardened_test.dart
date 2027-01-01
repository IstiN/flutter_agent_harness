// gh-2910 rework (PR #2911 review threads PRRT_kwDOTXdlLc7LGC_g) — the
// checkout tolerance must hold on EVERY mirror-seeded copy, not just the
// two the first lap patched.
//
// WHY: run 53051985509 died in "Checkout repository from local mirrors"
// on the fa-m5-3 arm64 CLI leg: a live writer re-populated the workspace
// after the gh-1600 prune, the clone retry loop's bare
// `rm -rf "$CLONE_TARGET"` hit the moving directory, and
// `set -euo pipefail` killed the step before attempt 3. The first lap
// hardened exactly two copies (ci.yml `binaries` desktop matrix,
// build-macos.yml `build-macos-cli`) and the review counted FIVE copies
// of the gh-1600 mirror-seeded checkout pattern — the three others
// (`build-macos.yml` `build-macos` — the producer that owns this
// train's "Size manifest + budget gate (mac zip)" step,
// `build-mobile.yml` `build-ios`, `build-mobile.yml` `submit-ios`)
// still carry the same failure mode on the same [self-hosted, macos-m5]
// pool where the orphan writer is alive.
//
// The test discovers the copies by PATTERN (every workflow step whose
// run script seeds a clone from the local mirror via
// `CLONE_TARGET="$GITHUB_WORKSPACE"`), so a sixth copy added tomorrow is
// guarded from birth instead of drifting invisibly (the review's exact
// complaint: "nothing in CI watches the three unpatched ones").
//
// RED prediction (recorded before running, on the un-patched tree):
//   - build-macos.yml `build-macos`  → AC1 fail (bare rms), AC2 fail
//     (no in-loop fallback), AC3 fail (single un-retried, un-guarded
//     `git clone --depth=1`)
//   - build-mobile.yml `build-ios`   → AC1 fail (bare rms), AC2 fail
//     (fallback runs once, before the loop), AC3 fail (no stall guard)
//   - build-mobile.yml `submit-ios`  → AC1 fail, AC2 fail, AC3 fail
//     (same shape as build-ios)
//   - ci.yml `binaries`, build-macos.yml `build-macos-cli` → green
//     (hardened in the first lap).
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

/// Every workflow step that seeds its clone from the persistent local
/// mirror through the gh-1600 sidecar protocol.
class MirrorCheckout {
  MirrorCheckout(this.file, this.job, this.step, this.script);

  final String file;
  final String job;
  final String step;
  final String script;

  String get id => '$file `$job`';

  /// Executable lines only — comments are prose (the gh-1600 rework
  /// comment literally mentions `rm -rf "$CLONE_TARGET"` and must not
  /// count as an occurrence; same convention as the ci_2453/ci_2612
  /// guards' _stripComments).
  late final String code = script
      .split('\n')
      .map((line) {
        final hash = line.indexOf('#');
        return hash == -1 ? line : line.substring(0, hash);
      })
      .join('\n');
}

List<MirrorCheckout> discoverMirrorCheckouts() {
  final found = <MirrorCheckout>[];
  final dir = Directory('.github/workflows');
  for (final entity
      in dir.listSync()..sort((a, b) => a.path.compareTo(b.path))) {
    if (!entity.path.endsWith('.yml') && !entity.path.endsWith('.yaml')) {
      continue;
    }
    final doc = loadYaml(File(entity.path).readAsStringSync());
    final jobs = doc['jobs'];
    if (jobs is! YamlMap) continue;
    jobs.forEach((jobKey, jobValue) {
      if (jobValue is! YamlMap) return;
      final steps = jobValue['steps'];
      if (steps is! YamlList) return;
      for (final step in steps) {
        if (step is! YamlMap) continue;
        final script = step['run']?.toString() ?? '';
        if (script.contains('CLONE_TARGET="\$GITHUB_WORKSPACE"')) {
          found.add(
            MirrorCheckout(
              entity.path,
              jobKey.toString(),
              step['name']?.toString() ?? '(unnamed)',
              script,
            ),
          );
        }
      }
    });
  }
  return found;
}

void main() {
  final checkouts = discoverMirrorCheckouts();

  test('sanity: all five known mirror-seeded copies are discovered', () {
    expect(
      checkouts.map((c) => '${c.file}:${c.job}').toSet(),
      containsAll(<String>{
        '.github/workflows/ci.yml:binaries',
        '.github/workflows/build-macos.yml:build-macos',
        '.github/workflows/build-macos.yml:build-macos-cli',
        '.github/workflows/build-mobile.yml:build-ios',
        '.github/workflows/build-mobile.yml:submit-ios',
      }),
      reason:
          'the discovery must see every gh-1600 mirror-seeded copy — '
          'a silent under-count would silently under-guard',
    );
  });

  test('AC1: every cleanup rm of \$CLONE_TARGET is tolerated on every copy '
      '(gh-2910)', () {
    final violations = <String>[];
    for (final c in checkouts) {
      final tolerated = RegExp(
        r'rm -rf "\$CLONE_TARGET" 2>/dev/null \|\| true',
      ).allMatches(c.code).length;
      final bare = RegExp(
        r'rm -rf "\$CLONE_TARGET"(?! 2>/dev/null \|\| true)',
      ).allMatches(c.code);
      if (bare.isNotEmpty) {
        violations.add(
          '${c.id} (${c.step}): ${bare.length} bare rm -rf "\$CLONE_TARGET" '
          'occurrence(s) — a bare rm aborts the checkout under set -euo '
          'pipefail exactly when the retry loop exists to survive a live '
          'writer re-populating the workspace mid-prune (gh-2910, run '
          '53051985509 arm64 leg)',
        );
      }
      if (tolerated < 3) {
        violations.add(
          '${c.id}: only $tolerated tolerated cleanup rm(s) — expected at '
          'least the sidecar-branch cleanup, the per-attempt cleanup and '
          'the trailing move-back cleanup all tolerated',
        );
      }
    }
    expect(violations, isEmpty);
  });

  test('AC2: the clone loop re-selects the target when the primary path '
      're-populates, on every copy (gh-2910)', () {
    final violations = <String>[];
    for (final c in checkouts) {
      final loopAt = c.code.indexOf(RegExp(r'for\s+\(?\(?\s*attempt'));
      if (loopAt == -1) {
        violations.add(
          '${c.id}: no bounded clone loop — a single clone attempt loses '
          'the whole job to one flaky attempt (gh-1692 AC3 lineage)',
        );
        continue;
      }
      final body = c.code.substring(loopAt);
      final fallback = body.indexOf(
        'CLONE_TARGET="\$GITHUB_WORKSPACE.checkout"',
      );
      if (fallback < 0) {
        violations.add(
          '${c.id}: the per-attempt dirty-target fallback is missing from '
          'INSIDE the clone loop — a writer re-populating the primary path '
          'after the pre-loop check pins every retry to the same losing '
          'target (gh-2910, run 53051985509: all 3 attempts failed '
          'identically)',
        );
        continue;
      }
      // `clone --` only matches the real git command — the loop's
      // own 'clone attempt N/M' echo line precedes it and must not
      // count.
      final clone = body.indexOf('clone --');
      if (fallback > clone) {
        violations.add(
          '${c.id}: the fallback must run BEFORE the git clone of the '
          'same attempt — a check placed after it is dead code',
        );
      }
    }
    expect(violations, isEmpty);
  });

  test('AC3: every mirror-seeded clone is bounded-retried and '
      'stall-guarded on every copy (gh-1644/gh-2910)', () {
    final violations = <String>[];
    for (final c in checkouts) {
      if (!c.code.contains('http.lowSpeedLimit')) {
        violations.add(
          '${c.id}: the clone is not under the gh-1644 stall guard '
          '(http.lowSpeedLimit/lowSpeedTime) — one Mac hosts '
          'fa-m5/-2/-3, and an unguarded wedged clone holds the job to '
          'its timeout-minutes ceiling (gh-2453: 44m45s zero-output '
          'fetch)',
        );
      }
    }
    expect(violations, isEmpty);
  });
}
