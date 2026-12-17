// gh-2642 rework — the self-healing golden gate must stay AUTOMATIC and a
// red verify must never end as a silent green.
//
// The informational downgrade of the legacy `ci.yml` macOS comparison
// (gh-2642 AC3) left the authoritative `golden-regen.yml` path behind a
// manually-added `golden-regen` label with no auto-labeler anywhere — a
// PR that changes rendering finishes green with no automatic pre-merge
// signal or baseline repair, re-opening exactly the 2026-11-10 drift
// class the removed hunk documents (merge green, redden the nightly
// hours later). Separately, a red verify whose `--update-goldens`
// re-capture is byte-identical ends as a fully green run with no
// artifact — the "silent green" shape AC2 forbids, reached from the red
// side — because unlike the legacy leg, golden-regen.yml uploaded no
// failure diffs.
//
// Actions workflows never execute in the PR run, so these contracts are
// pinned at the YAML level (the ci_1267_path_triggered_legs_test.dart
// static pattern): cheap, deterministic, exactly the layer the fixes
// live at. The existing loop-guard / fork / non-main / PAT-push
// contracts of the same jobs are re-pinned so the rework edits cannot
// silently drop them.
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();
YamlMap jobsOf(String workflowPath) =>
    loadYaml(read(workflowPath))['jobs'] as YamlMap;

const ci = '.github/workflows/ci.yml';
const goldenRegen = '.github/workflows/golden-regen.yml';

YamlMap stepById(YamlMap job, String id) => (job['steps'] as YamlList)
    .map((s) => s as YamlMap)
    .firstWhere((s) => s['id'] == id);

/// Find the first step whose `name` contains [needle].
YamlMap stepByName(YamlMap job, String needle) => (job['steps'] as YamlList)
    .map((s) => s as YamlMap)
    .firstWhere((s) => s['name'].toString().contains(needle));

void main() {
  final body = read(ci);
  final jobs = jobsOf(ci);

  group('gh-2642 R1 — the authoritative golden path auto-arms', () {
    test(
      'ci.yml carries a golden-regen-arm job reusing the changes classifier',
      () {
        expect(
          jobs['golden-regen-arm'],
          isA<YamlMap>(),
          reason:
              'nothing auto-applies the golden-regen label: with the '
              'legacy leg informational, the repair path is strictly '
              'manual and the PR-time drift hole is re-opened',
        );
        final arm = jobs['golden-regen-arm'] as YamlMap;
        final needs = arm['needs'];
        expect(
          needs.toString(),
          contains('changes'),
          reason:
              'the reviewer-specified wiring: reuse needs.changes.outputs '
              'so the arm triggers on the SAME app/shared diff that runs '
              'the informational leg',
        );
      },
    );

    test('the arm fires on app/shared diffs under the same event gates', () {
      final arm = jobs['golden-regen-arm'] as YamlMap;
      final cond = arm['if'].toString();
      // ci.yml is dispatch-only (the SM fires workflow_dispatch on PR
      // heads); the pull_request half mirrors the established leg idiom.
      expect(cond, contains("github.event_name == 'workflow_dispatch'"));
      expect(cond, contains("github.event_name == 'pull_request'"));
      expect(
        cond,
        contains("needs.changes.outputs.app == 'true'"),
        reason: 'a rendering-changing PR diff must arm the repair path',
      );
      expect(cond, contains("needs.changes.outputs.shared == 'true'"));
    });

    test('the arm rides RELEASE_PAT — a GITHUB_TOKEN label can never fire '
        'the golden-regen workflow', () {
      final arm = jobs['golden-regen-arm'] as YamlMap;
      final armStep = stepByName(arm, 'golden-regen');
      final env = armStep['env'] as YamlMap;
      expect(
        env['GH_TOKEN'].toString(),
        contains('secrets.RELEASE_PAT'),
        reason:
            'events triggered by GITHUB_TOKEN do not create workflow '
            'runs — the labeled event would fire and golden-regen.yml '
            'would never start (same reason the watchdog retrigger and '
            'the commit-back push ride the PAT)',
      );
      expect(env['GH_TOKEN'].toString(), isNot(contains('github.token')));
    });

    test('the arm skips loudly when RELEASE_PAT is unavailable (fork PRs)', () {
      final arm = jobs['golden-regen-arm'] as YamlMap;
      final armStep = stepByName(arm, 'golden-regen');
      final run = armStep['run'].toString();
      expect(
        armStep['env']['HAS_PAT'].toString(),
        contains("secrets.RELEASE_PAT != ''"),
      );
      expect(
        run,
        contains('HAS_PAT'),
        reason:
            'fork PRs get no secrets: a hard failure there would redden '
            'every fork validation dispatch',
      );
      expect(
        run,
        contains('::notice::'),
        reason: 'the skip must be visible in the run, never silent',
      );
    });

    test('the arm resolves the PR from the validated head SHA', () {
      final arm = jobs['golden-regen-arm'] as YamlMap;
      final run = stepByName(arm, 'golden-regen')['run'].toString();
      expect(
        run,
        contains('commits/'),
        reason:
            'SM validation dispatches carry NO pull_request context, so '
            'github.event.pull_request.number is empty — the open PR must '
            'be resolved from the head SHA (the #1267 dispatch-arm model)',
      );
      expect(
        run,
        contains('select(.state == "open")'),
        reason:
            'a merged/closed PR sharing the head SHA must never be '
            'armed',
      );
    });

    test('the arm is idempotent — no second labeled event on an armed PR', () {
      final arm = jobs['golden-regen-arm'] as YamlMap;
      final run = stepByName(arm, 'golden-regen')['run'].toString();
      expect(
        run,
        contains('labels'),
        reason:
            're-labeling an already-armed PR is a no-op event-wise, but '
            'the check keeps every validation dispatch cheap. A second '
            'labeled event on a green head stays impossible; since the '
            'gh-2642 rework the automation itself removes + re-adds the '
            'label when the informational comparison fails (R3) — '
            'still no regen loop (the [golden-regen] head guard)',
      );
    });

    test('the informational leg documents the restored automatic path', () {
      expect(
        body,
        contains('golden-regen-arm'),
        reason:
            'the flutter-app-goldens comment block must not claim the '
            'label is manual-only after the arm exists',
      );
    });
  });
  group(
    'gh-2642 R3 — drift on ANY head re-arms the repair (thread PRRT_kwDOTXdlLc7AL9oe)',
    () {
      test(
        'the informational leg exposes its pixel verdict as a job output',
        () {
          final leg = jobs['flutter-app-goldens'] as YamlMap;
          final outputs = leg['outputs'];
          expect(
            outputs,
            isA<YamlMap>(),
            reason:
                'the arm must read the comparison verdict of the SAME head '
                'it validates — without the exposed outcome it cannot tell '
                'drift from stability and the arm stays one-shot per PR',
          );
          expect(
            (outputs as YamlMap)['golden-reg'].toString(),
            contains('steps.golden-reg.outcome'),
            reason:
                'steps.golden-reg is continue-on-error, so its OUTCOME '
                '(not the job result) is the only pixel-drift signal',
          );
        },
      );

      test('the arm needs the informational leg', () {
        final arm = jobs['golden-regen-arm'] as YamlMap;
        expect(
          arm['needs'].toString(),
          contains('flutter-app-goldens'),
          reason:
              'the reviewer-specified wiring: arm off the informational '
              "leg's outcome — a leg still running or failed on setup "
              'must not re-arm the repair path',
        );
      });

      test('a red comparison on ANY head removes and re-adds the label', () {
        final arm = jobs['golden-regen-arm'] as YamlMap;
        final step = stepByName(arm, 'golden-regen');
        final env = step['env'] as YamlMap;
        expect(
          env['GOLDEN_REG'].toString(),
          contains('needs.flutter-app-goldens.outputs.golden-reg'),
          reason: 'the re-arm decision must consume the exposed verdict',
        );
        final run = step['run'].toString();
        expect(
          run,
          contains('"\$GOLDEN_REG" = \'failure\''),
          reason: 'drift is signaled exactly by outcome failure',
        );
        expect(
          run,
          contains('--remove-label golden-regen'),
          reason:
              'a present label fires no second labeled event, so the '
              'stale label must be removed before the re-add',
        );
        expect(
          run,
          contains('--add-label golden-regen'),
          reason:
              'the re-add fires the one labeled event golden-regen.yml '
              'listens to — the unlabeled event fires nothing',
        );
        expect(
          run,
          contains('::warning::'),
          reason:
              'the re-arm must be visible on the run — a silently '
              're-added label hides why the macOS repair path started',
        );
      });

      test('the re-arm stays loop-safe and fork-safe', () {
        final run = stepByName(
          jobs['golden-regen-arm'] as YamlMap,
          'golden-regen',
        )['run'].toString();
        // The re-arm branch sits BEHIND the fork guard: no PAT, no labels.
        final rearm = run.indexOf('--remove-label');
        final forkGuard = run.indexOf('HAS_PAT');
        expect(
          rearm,
          greaterThan(forkGuard),
          reason:
              'fork PRs carry no secrets — the remove + re-add must never '
              'run there (the notice-and-skip path precedes it)',
        );
        // Loop safety lives in golden-regen.yml (pinned below): on a
        // [golden-regen] auto-commit head whose comparison STILL fails,
        // the re-add starts a run that check-head skips — no new head is
        // ever created, so the re-arm cannot loop.
        final regen = jobsOf(goldenRegen)['regen'] as YamlMap;
        expect(
          regen['if'].toString(),
          contains("needs.check-head.outputs.skip == 'false'"),
          reason:
              'a re-arm on a [golden-regen] head must be skipped by the '
              'loop guard, not re-capture the same head forever',
        );
      });
    },
  );

  group('gh-2642 R2 — a red verify is never a silent green', () {
    final regen = jobsOf(goldenRegen)['regen'] as YamlMap;

    test('verify keeps its regen-trigger contract', () {
      final verify = stepById(regen, 'verify');
      expect(
        verify['continue-on-error'].toString(),
        'true',
        reason: 'a red comparison is the regen trigger, not a job failure',
      );
      final capture = stepById(regen, 'capture');
      expect(
        capture['if'].toString(),
        contains("steps.verify.outcome == 'failure'"),
        reason: 'a GREEN verify must arm nothing (AC2 no-op contract)',
      );
    });

    test('a byte-identical re-capture is detected, not swallowed', () {
      final flake = stepById(regen, 'flake');
      expect(
        flake['if'].toString(),
        contains("steps.verify.outcome == 'failure'"),
        reason: 'the detector rides the same armed-on-red gate as capture',
      );
      expect(
        flake['run'].toString(),
        contains('git status'),
        reason:
            'byte-identical capture == empty worktree change in '
            'flutter_app/test/goldens/goldens — the only in-job signal that '
            'the comparison itself is non-deterministic',
      );
    });

    test('the flake shape emits a visible warning', () {
      final run = stepById(regen, 'flake')['run'].toString();
      expect(
        run,
        contains('::warning::'),
        reason:
            'a green run whose verify was RED must leave more than log '
            'text: the reviewer-required warning annotation surfaces on '
            'the run summary and the PR check',
      );
    });

    test(
      'the flake shape uploads the verify failure diffs like the ci.yml leg',
      () {
        final uploadSteps = (regen['steps'] as YamlList)
            .map((s) => s as YamlMap)
            .where(
              (s) => s['uses'].toString().startsWith('actions/upload-artifact'),
            )
            .toList();
        final flakeUpload = uploadSteps
            .where(
              (s) => s['with']['path'].toString().contains(
                'test/goldens/failures',
              ),
            )
            .toList();
        expect(
          flakeUpload,
          isNotEmpty,
          reason:
              'golden-regen.yml never uploaded the failure diffs — a '
              'suspicious non-deterministic comparison had no artifact to '
              'eyeball (unlike the legacy ci.yml leg)',
        );
        expect(
          flakeUpload.single['if'].toString(),
          allOf(
            contains("steps.verify.outcome == 'failure'"),
            contains("steps.flake.outputs.changed != 'true'"),
          ),
          reason:
              'upload only for the byte-identical flake shape; the '
              'healing path (changed=true) needs no failure-diff artifact',
        );
        expect(
          flakeUpload.single['with']['if-no-files-found'].toString(),
          'ignore',
          reason:
              'flutter_test may not write diffs for every failure shape — '
              'the warning annotation must not depend on the artifact',
        );
      },
    );
  });

  group('gh-2642 rework — existing self-healing contracts stay pinned', () {
    final jobs = jobsOf(goldenRegen);

    test('the [golden-regen] loop guard still gates the capture job', () {
      final regen = jobs['regen'] as YamlMap;
      expect((regen['needs'] as String?), contains('check-head'));
      expect(
        regen['if'].toString(),
        contains("needs.check-head.outputs.skip == 'false'"),
      );
      expect(
        stepById(jobs['check-head'] as YamlMap, 'head')['run'].toString(),
        contains('[golden-regen]'),
      );
    });

    test('commit-back stays fork-guarded, non-main and non-forcing', () {
      final commit = jobs['commit-baselines'] as YamlMap;
      final cond = commit['if'].toString();
      expect(cond, contains('head.repo.full_name == github.repository'));
      expect(cond, contains("head.ref != 'main'"));
      final push = (commit['steps'] as YamlList)
          .map((s) => s as YamlMap)
          .last['run']
          .toString();
      expect(
        push,
        contains("git push origin \"HEAD:\${HEAD_REF}\""),
        reason: 'a normal branch push only — never a force-push',
      );
      expect(push, isNot(contains('--force')));
    });

    test(
      'the re-capture escape hatch is documented for [golden-regen] heads',
      () {
        final body = read(goldenRegen);
        for (final doc in <String>[
          goldenRegen,
          'docs/ci.md',
          'docs/agents/golden-tests.md',
        ]) {
          expect(
            read(doc),
            contains('push a new commit first'),
            reason:
                '$doc: "remove and re-add the label" silently no-ops on a '
                '[golden-regen] head — the check-head guard skips it; an '
                'operator must know to push a new commit first, or the '
                're-capture request vanishes into a ::notice',
          );
        }
        expect(body, isNot(contains('goldenss')));
      },
    );

    test(
      'golden-regen cancels in-flight macOS runs when re-armed or when the PR closes',
      () {
        final doc = loadYaml(read(goldenRegen)) as YamlMap;
        final onBlock = doc['on'] as YamlMap;
        final types = (onBlock['pull_request']['types'] as YamlList)
            .map((t) => t.toString())
            .toList();
        expect(types, containsAll(<String>['labeled', 'closed']));
        final concurrency = doc['concurrency'] as YamlMap;
        expect(
          concurrency['group'].toString(),
          'golden-regen-\${{ github.event.pull_request.number }}',
        );
        expect(concurrency['cancel-in-progress'], isTrue);
        final checkHead = jobs['check-head'] as YamlMap;
        expect(
          checkHead['if'].toString(),
          contains("github.event.action == 'labeled'"),
          reason:
              'a closed event enters the concurrency group to cancel the '
              'in-flight macOS job and then skips check-head cleanly',
        );
      },
    );
  });
}
