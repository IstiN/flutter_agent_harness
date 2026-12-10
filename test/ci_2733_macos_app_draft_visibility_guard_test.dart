// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-2733 ([ci-red] v1.0.866, run 48448247255, job 148831409538): the
/// `macos-app` job ("macOS app set (pre-stage wait)") went red — cancelled
/// by its own 200-minute `timeout-minutes` after its final-wait loop spun
/// silently for ~2 hours (03:20:04 → 05:15:32; the orphan-process teardown
/// killed a live `bash` + `sleep` pair, proving the loop was polling, not
/// hung).
///
/// Root cause: the job's `GITHUB_TOKEN` held `contents: read`. GitHub makes
/// DRAFT releases visible only to tokens with write (push) access, and the
/// job's whole contract is to judge the macOS app set on the still-draft
/// release (`scripts/release_macos_app_assets.sh` → `probe_release()` →
/// `gh release view <tag> --json isDraft,assets`). Every draft probe
/// answered 404 → rc 3 ("draft pending") → `judge()` silently computed a
/// full-set miss from an empty asset list — the rc-3 path prints nothing —
/// so the loop slept on forever. The dispatched child (build-macos run
/// 48452358993, its own token has `contents: write`) attached the full
/// 13-asset set to draft v1.0.866 at 03:18:59; the parent never saw it, the
/// publish was delayed ~2 h, and the run filed this ci-red. The release
/// itself shipped correctly (the child beat the publish flip; the
/// post-publish gate passed on the now-published release — a published
/// release IS visible to a read-only token, which is exactly why the gate
/// job passed while the wait job went red).
///
/// The in-repo precedent states the requirement verbatim: `windows-app`
/// (gh-2637) probes the same draft with `contents: write`, its ci.yml
/// comment calling the probe "the one the repo already relies on for draft
/// visibility". `macos-app` (gh-2718) is the only draft-probing leg that
/// got `contents: read`.
///
/// Fix under test: `macos-app` declares `contents: write` (never a writer
/// of repository content — the elevation exists solely for draft
/// visibility).
///
///  AC1  the `macos-app` job declares `contents: write`;
///  AC2  never-again across EVERY ci.yml job: any job that invokes
///       `scripts/release_macos_app_assets.sh` with the `run` subcommand —
///       the draft-window waiter (`run <tag>` judges the DRAFT, unlike the
///       post-publish-gate subcommand which judges the published release) —
///       must declare `contents: write`, so a renamed/copied waiter can
///       never regress to a read-only token and silently go blind again.
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const ciYml = '.github/workflows/ci.yml';
const waiterScript = 'scripts/release_macos_app_assets.sh';

/// Job-level `contents:` permission of a ci.yml job ("" when the job does
/// not declare a contents scope).
String contentsPermission(YamlMap job) {
  final permissions = job['permissions'];
  if (permissions is! YamlMap) return '';
  final value = permissions['contents'];
  return value?.toString() ?? '';
}

/// Every step-level `run:` script in the workflow, keyed `job / #index
/// step-name` for failure messages.
Map<String, String> runScripts(YamlMap ci) {
  final jobs = ci['jobs'] as YamlMap;
  final out = <String, String>{};
  jobs.forEach((jobKey, jobValue) {
    final steps = (jobValue as YamlMap)['steps'];
    if (steps is! YamlList) return;
    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      if (step is! YamlMap) continue;
      final run = step['run'];
      if (run is! String) continue;
      final name = step['name'] ?? step['id'] ?? '<unnamed>';
      out['$jobKey / #$i $name'] = run;
    }
  });
  return out;
}

/// True when the script invokes the waiter's `run` subcommand —
/// `release_macos_app_assets.sh run <tag>` (the DRAFT-window waiter).
///
/// Matches the literal-path form (`bash scripts/release_macos_app_assets.sh
/// run "$TAG"`) and — gh-2733 review hardening — a shell-variable
/// indirection (`WAITER=<path>; "$WAITER" run "$TAG"`): a `$VAR`/`${VAR}`
/// reference immediately followed by the `run` subcommand, credited only
/// when the waiter path is referenced somewhere in the script, so a
/// capture-into-a-variable refactor cannot regress past the guard
/// silently (the detector fails closed).
bool invokesDraftWindowWaiter(String script) {
  final literalRun = RegExp(
    RegExp.escape(waiterScript) +
        r'\s+(?:"?\$?\{?[A-Za-z_][A-Za-z0-9_]*\}?"?\s+)?run\b',
  );
  if (literalRun.hasMatch(script)) return true;
  // Variable-indirected invocation: `"$WAITER" run` / `$WAITER run` /
  // `"${WAITER}" run`. Only credited when the script references the waiter
  // path somewhere — otherwise `$VAR run` text unrelated to the waiter is
  // not a waiter call.
  if (!script.contains(waiterScript)) return false;
  return RegExp(r'"?\$\{?[A-Za-z_][A-Za-z0-9_]*\}?"?\s+run\b').hasMatch(script);
}

void main() {
  final yml = File(ciYml).readAsStringSync();
  final ci = loadYaml(yml) as YamlMap;
  final jobs = ci['jobs'] as YamlMap;

  group('invokesDraftWindowWaiter detector (gh-2733 review hardening)', () {
    test('matches the literal-path form used by ci.yml (macos-app wait)', () {
      const literal =
          'bash scripts/release_macos_app_assets.sh run '
          '"\${GITHUB_REF_NAME}" \\\n    --timeout-mins 200';
      expect(invokesDraftWindowWaiter(literal), isTrue);
    });

    test(r'matches a variable-indirected invocation ("$WAITER" run "$TAG")', () {
      // The exact refactor the gh-2733 review thread calls out: the path
      // captured into a shell variable, then invoked as `"$WAITER" run`.
      const indirected =
          'WAITER=scripts/release_macos_app_assets.sh; "\$WAITER" run "\$TAG"';
      expect(
        invokesDraftWindowWaiter(indirected),
        isTrue,
        reason:
            r'a $VAR-indirection must not dodge the draft-visibility '
            'guard (the detector must fail closed, not open)',
      );
    });

    test(r'matches quoted-assignment and "${WAITER}" indirection', () {
      const quoted =
          'WAITER="scripts/release_macos_app_assets.sh"\n'
          '"\$WAITER" run "\$TAG"';
      const braced =
          'WAITER="scripts/release_macos_app_assets.sh"\n'
          '"\${WAITER}" run "\$TAG"';
      expect(invokesDraftWindowWaiter(quoted), isTrue);
      expect(invokesDraftWindowWaiter(braced), isTrue);
    });

    test('matches the unquoted-assignment indirection form', () {
      const unquoted =
          'WAITER=scripts/release_macos_app_assets.sh\n'
          '\$WAITER run "\$TAG"';
      expect(invokesDraftWindowWaiter(unquoted), isTrue);
    });

    test('never flags the post-publish-gate subcommand', () {
      const gate =
          'bash scripts/release_macos_app_assets.sh post-publish-gate "\$TAG"';
      const gateIndirected =
          'WAITER=scripts/release_macos_app_assets.sh\n'
          '"\$WAITER" post-publish-gate "\$TAG"';
      expect(invokesDraftWindowWaiter(gate), isFalse);
      expect(invokesDraftWindowWaiter(gateIndirected), isFalse);
    });

    test('variable arm only fires when the waiter path is referenced', () {
      const unrelated = 'echo "\$SOMEVAR"\ngh run watch "\$RUN_ID"';
      expect(invokesDraftWindowWaiter(unrelated), isFalse);
    });
  });

  test(
    'AC1: macos-app declares contents: write (draft-release visibility)',
    () {
      final job = jobs['macos-app'] as YamlMap?;
      expect(job, isNotNull, reason: 'ci.yml must keep the macos-app job');
      final permission = contentsPermission(job!);
      expect(
        permission,
        'write',
        reason:
            'gh-2733: the macos-app job judges the macOS app set on the '
            'still-DRAFT release (gh release view), and GitHub hides draft '
            'releases from tokens without write access — with contents: read '
            'every draft probe 404s (rc 3), judge() silently misses, and the '
            'final-wait loop spins to the 200-min job timeout (run '
            '48448247255). windows-app (gh-2637) is the precedent: its draft '
            'probe rides contents: write.',
      );
    },
  );

  test(
    'AC2: every job invoking the draft-window waiter (release_macos_app_assets.sh run) '
    'declares contents: write',
    () {
      final offenders = <String>[];
      runScripts(ci).forEach((key, script) {
        if (!invokesDraftWindowWaiter(script)) return;
        final jobKey = key.split(' / ').first;
        final job = jobs[jobKey] as YamlMap?;
        if (job == null) return; // step lives in a composite action, not a job
        if (contentsPermission(job) != 'write') {
          final perm = contentsPermission(job);
          offenders.add(
            '$jobKey (contents: ${perm.isEmpty ? '<unset>' : perm})',
          );
        }
      });
      expect(
        offenders,
        isEmpty,
        reason:
            'gh-2733: `release_macos_app_assets.sh run` judges the macOS app '
            'set on the DRAFT release; a job running it under contents: read '
            'cannot see the draft (GitHub hides drafts from read-only tokens), '
            'every probe 404s into the silent rc-3 path, and the bounded wait '
            'burns its whole timeout blind. Draft-window waiters must hold '
            'contents: write (gh-2637 windows-app precedent). Offenders: '
            '$offenders',
      );
    },
  );
}
