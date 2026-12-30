// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// gh-2872 — IT-CIRED-SCOPE-SKIP-* / IT-CIRED-FAILCLOSED-* /
/// IT-CIRED-ENTRYPOINTS-* / REG-CIRED-*: the workflow wiring of the
/// release-train circuit breaker, pinned as static YAML-shape asserts (the
/// repo's ci_red_report / ci_2830_workflow_gate_wiring pattern — there is
/// no Actions runtime in the gate, so the shape IS the behavior).
///
/// Pinned here:
///   W-1  the `ci-red-gate` preflight job exists on the tag/release arms
///        only — never on PR/dispatch/schedule events (UC-5);
///   W-2  scope independence: binaries carries the row-level platform gate
///        on EVERY work step; web-spa/build-extension/windows-app/macos-app
///        gate on their own scope output only (a macos blocker can never
///        skip a windows leg and vice versa, AC3);
///   W-3  fail-closed publication: release-provenance + macos-app-gate +
///        release-asset-smoke + installer-smoke + install-pin-bump +
///        publish all key on `publish_fail_closed != 'true'` (AC4) while
///        the required-assets assert stays wired inside provenance (never
///        bypassed);
///   W-4  no tracker spam: ci-red-report keys on failure/cancelled only —
///        `skipped` (the intentional blocked-train state) is never a red
///        source (AC5), and the gate job is read-only;
///   W-5  the marker writer is wired into ci-red-report (AC1);
///   W-6  entry points: build-macos.yml / build-windows.yml carry a child
///        `ci-red-gate` job and EVERY other job gates on its scope;
///        daily-publish's cli/windows legs probe before dispatch (E8/AC7);
///   W-7  PR validation jobs never consume the gate;
///   W-8  train-draft-guard exports the blocked scopes (D5 visibility: a
///        blocked train's draft is reclaimed, loudly).
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

YamlMap jobsOf(String path) => (loadYaml(read(path))['jobs'] as YamlMap);

List<String> needsOf(YamlMap job) {
  final needs = job['needs'];
  if (needs == null) return const <String>[];
  if (needs is String) return <String>[needs];
  return (needs as YamlList).map((n) => n.toString()).toList();
}

List<Map<String, dynamic>> stepsOf(YamlMap job) {
  final steps = job['steps'] as YamlList? ?? YamlList();
  return steps.map((s) => Map<String, dynamic>.from(s as YamlMap)).toList();
}

bool jobReferencesGate(YamlMap job, {required String output}) =>
    job['if']?.toString().contains(output) ?? false;

void main() {
  group('W-1 — the ci-red-gate preflight job', () {
    final jobs = jobsOf('.github/workflows/ci.yml');
    final job = jobs['ci-red-gate'] as YamlMap?;
    test('exists, cheap, read-only, fail-open', () {
      expect(job, isNotNull, reason: 'the ci-red-gate job must exist');
      expect(job!['timeout-minutes'], 5);
      expect(
        job['continue-on-error'].toString(),
        'true',
        reason: 'an infra-blind breaker must not redden the train (AC6)',
      );
      final perms = job['permissions'] as YamlMap;
      expect(perms['issues'], 'read', reason: 'the gate never writes issues');
    });

    test('arms on tag pushes and release events ONLY (UC-5)', () {
      final ifText = job!['if'].toString();
      expect(ifText, contains("github.event_name == 'push'"));
      expect(ifText, contains("startsWith(github.ref, 'refs/tags/v')"));
      expect(ifText, contains("github.event_name == 'release'"));
      // The PR validation arm is a workflow_dispatch — it must never
      // consume the release-only breaker.
      expect(
        ifText.contains('workflow_dispatch') ||
            ifText.contains('pull_request') ||
            ifText.contains('schedule'),
        isFalse,
        reason: 'PR validation and schedule ticks never skip on ci-red',
      );
    });

    test('exposes per-scope booleans + publish_fail_closed', () {
      final outputs = job!['outputs'] as YamlMap;
      for (final key in [
        'blocked',
        'blocked_scopes',
        'blocked_macos',
        'blocked_windows',
        'blocked_linux',
        'blocked_web',
        'blocked_extension',
        'blocked_provenance',
        'blocked_publish',
        'blocked_quality_gate',
        'publish_fail_closed',
        'blockers',
      ]) {
        expect(outputs.containsKey(key), isTrue, reason: 'output $key');
      }
    });
  });

  group('W-2 — scope independence (IT-CIRED-SCOPE-SKIP, AC3)', () {
    final jobs = jobsOf('.github/workflows/ci.yml');

    test('binaries: row-level platform gate on every work step', () {
      final job = jobs['binaries'] as YamlMap;
      expect(needsOf(job), contains('ci-red-gate'));
      final steps = stepsOf(job);
      final gateStep = steps.where(
        (s) => (s['name']?.toString() ?? '').contains('Platform scope gate'),
      );
      expect(gateStep, hasLength(1), reason: 'the row gate step must exist');
      const skipCond = "steps.scope-gate.outputs.skip != 'true'";
      var workSteps = 0;
      for (final s in steps) {
        final name = (s['name'] ?? s['uses'] ?? s['run'] ?? '').toString();
        final stepIf = s['if']?.toString() ?? '';
        if (name.contains('Platform scope gate')) continue;
        if (stepIf.startsWith('always()')) {
          // the per-row draft lifecycle guard is failure-only — a skipped
          // row never arms it (job.status stays success)
          continue;
        }
        workSteps += 1;
        expect(
          stepIf.contains(skipCond),
          isTrue,
          reason: 'binaries step "$name" must key on the row gate',
        );
      }
      expect(
        workSteps,
        greaterThan(8),
        reason: 'the matrix work must be gated',
      );
    });

    test('each asset/app leg keys on its OWN scope output only', () {
      final cases = <String, String>{
        'web-spa': 'blocked_web',
        'build-extension': 'blocked_extension',
        'windows-app': 'blocked_windows',
        'macos-app': 'blocked_macos',
      };
      cases.forEach((jobId, output) {
        final job = jobs[jobId] as YamlMap;
        expect(needsOf(job), contains('ci-red-gate'), reason: jobId);
        final ifText = job['if'].toString();
        expect(
          ifText,
          contains("needs.ci-red-gate.outputs.$output != 'true'"),
          reason: '$jobId must skip only when $output is blocked',
        );
        // Independence: no job may reference a FOREIGN platform scope.
        for (final foreign in [
          'blocked_macos',
          'blocked_windows',
          'blocked_linux',
          'blocked_web',
          'blocked_extension',
        ].where((o) => o != output)) {
          expect(
            ifText.contains(foreign),
            isFalse,
            reason: '$jobId must not consult $foreign (E1-class leak)',
          );
        }
      });
    });

    test('PR/dispatch-only jobs never consume the gate (W-7/UC-5)', () {
      for (final entry in jobs.entries) {
        final job = entry.value as YamlMap;
        final ifText = job['if']?.toString() ?? '';
        final needs = needsOf(job).join(' ');
        if (ifText.contains('pull_request') ||
            entry.key == 'binaries-pr' ||
            entry.key == 'binaries-smoke-gate') {
          expect(
            needs.contains('ci-red-gate') || ifText.contains('ci-red-gate'),
            isFalse,
            reason:
                '${entry.key} is PR/validation-scoped — the release-only '
                'breaker must not touch it',
          );
        }
      }
      // The PR binaries twin keeps its needs untouched.
      expect(
        needsOf(jobs['binaries-pr'] as YamlMap),
        isNot(contains('ci-red-gate')),
      );
    });
  });

  group('W-3 — fail-closed publication (IT-CIRED-FAILCLOSED, AC4)', () {
    final jobs = jobsOf('.github/workflows/ci.yml');
    test('the whole publication path keys on publish_fail_closed', () {
      for (final jobId in [
        'release-provenance',
        'macos-app-gate',
        'release-asset-smoke',
        'installer-smoke',
        'install-pin-bump',
        'publish',
      ]) {
        final job = jobs[jobId] as YamlMap;
        expect(
          needsOf(job),
          contains('ci-red-gate'),
          reason: '$jobId must read the gate',
        );
        expect(
          job['if'].toString(),
          contains("needs.ci-red-gate.outputs.publish_fail_closed != 'true'"),
          reason: '$jobId must skip fail-closed on any blocked scope',
        );
      }
    });

    test('the gh-1832 required-assets assert stays wired in provenance', () {
      // Fail-closed skipping must never degrade into bypassing the asset
      // assert: the gate skips the JOB, the assert still runs whenever the
      // job runs.
      final job = jobs['release-provenance'] as YamlMap;
      final scripts = stepsOf(job)
          .map((s) => (s['run'] ?? '').toString())
          .where((r) => r.contains('assert_release_assets.sh'));
      expect(scripts, hasLength(1), reason: 'assert_release_assets.sh intact');
      expect(
        read('scripts/release_required_assets.txt'),
        contains('fa-macos-arm64.tar.gz'),
        reason: 'the required set is untouched by gh-2872',
      );
    });

    test('provenance keeps the gh-2436 rerunnable arm', () {
      final ifText = (jobs['release-provenance'] as YamlMap)['if'].toString();
      expect(ifText, contains("needs.binaries.result != 'skipped'"));
      expect(
        ifText.contains("needs.binaries.result == 'success'"),
        isFalse,
        reason: 'the == success trap is banned (gh-2436)',
      );
    });

    test('train-draft-guard exports the blocked scopes (W-8/D5)', () {
      final job = jobs['train-draft-guard'] as YamlMap;
      expect(needsOf(job), contains('ci-red-gate'));
      final run = stepsOf(job)
          .map((s) => (s['run'] ?? '').toString())
          .firstWhere((r) => r.contains('release_train_draft_guard.sh'));
      expect(run, contains('BLOCKED_SCOPES'));
      expect(run, contains('release_train_draft_guard.sh'));
    });
  });

  group('W-4/W-5 — no spam + the marker writer (AC1/AC5)', () {
    final jobs = jobsOf('.github/workflows/ci.yml');
    test('ci-red-report never keys on skipped', () {
      final ifText = (jobs['ci-red-report'] as YamlMap)['if'].toString();
      expect(
        ifText.contains("== 'skipped'"),
        isFalse,
        reason: 'intentional blocked skips are not a red source (AC5)',
      );
    });

    test('ci-red-report writes the scope marker via the shared classifier', () {
      final job = jobs['ci-red-report'] as YamlMap;
      final run = stepsOf(job)
          .map((s) => (s['run'] ?? '').toString())
          .firstWhere((r) => r.contains('ci_red_scopes.sh'));
      expect(run, contains('rows-to-scopes'));
      expect(run, contains('ci_red_scopes.sh marker'));
      // the classifier owns the marker format; the writer consumes it
      expect(read('scripts/ci_red_scopes.sh'), contains('fa-ci-red-scopes'));
    });

    test('the gate scripts never write issues/comments', () {
      for (final script in [
        'scripts/ci_red_gate.sh',
        'scripts/ci_red_scopes.sh',
      ]) {
        final src = read(script);
        expect(src.contains('gh issue create'), isFalse, reason: script);
        expect(src.contains('gh issue comment'), isFalse, reason: script);
        expect(
          src.contains('issue create') || src.contains('issue comment'),
          isFalse,
          reason: script,
        );
      }
    });
  });

  group('W-6 — entry points (IT-CIRED-ENTRYPOINTS, AC7/E8)', () {
    test('build-macos.yml: every job gates on blocked_macos', () {
      final jobs = jobsOf('.github/workflows/build-macos.yml');
      expect(
        jobs['ci-red-gate'],
        isNotNull,
        reason: 'the child guard job must exist',
      );
      expect(
        (jobs['ci-red-gate'] as YamlMap)['continue-on-error'].toString(),
        'true',
      );
      // version is pure git metadata and a SIBLING of the gate (never a
      // dependent): a serialized 5m gate head would push the child
      // worst-case 345 → 350 and eat the ≥15m margin the daily cli
      // watcher's #351 arithmetic needs under the 360m leg timeout (CI
      // dispatch_watch_test regression). Pin the parallelization.
      expect(
        needsOf(jobs['version'] as YamlMap),
        isNot(contains('ci-red-gate')),
        reason:
            'build-macos version must stay OFF the gate critical path '
            '(#351 worst-case 345m + ≥15m margin under the 360m leg)',
      );
      jobs.forEach((name, job) {
        if (name == 'ci-red-gate' || name == 'version') return;
        expect(
          needsOf(job as YamlMap),
          contains('ci-red-gate'),
          reason: 'build-macos job $name must consume the child guard',
        );
        expect(
          job['if'].toString(),
          contains("needs.ci-red-gate.outputs.blocked_macos != 'true'"),
          reason: 'build-macos job $name must gate on blocked_macos',
        );
      });
    });

    test('build-windows.yml: every job gates on blocked_windows', () {
      final jobs = jobsOf('.github/workflows/build-windows.yml');
      expect(jobs['ci-red-gate'], isNotNull);
      expect(
        needsOf(jobs['version'] as YamlMap),
        isNot(contains('ci-red-gate')),
        reason:
            'build-windows version mirrors build-macos: pure metadata, '
            'never a gate dependent',
      );
      jobs.forEach((name, job) {
        if (name == 'ci-red-gate' || name == 'version') return;
        expect(
          needsOf(job as YamlMap),
          contains('ci-red-gate'),
          reason: 'build-windows job $name must consume the child guard',
        );
        expect(
          job['if'].toString(),
          contains("needs.ci-red-gate.outputs.blocked_windows != 'true'"),
          reason: 'build-windows job $name must gate on blocked_windows',
        );
      });
    });

    test('daily-publish cli/windows legs probe before dispatch', () {
      final jobs = jobsOf('.github/workflows/daily-publish.yml');
      for (final entry in <String, String>{
        'cli': 'macos',
        'windows': 'windows',
      }.entries) {
        final job = jobs[entry.key] as YamlMap;
        final steps = stepsOf(job);
        final probe = steps.where(
          (s) => (s['run']?.toString() ?? '').contains(
            'ci_red_gate.sh --is-blocked ${entry.value}',
          ),
        );
        expect(
          probe,
          hasLength(1),
          reason: '${entry.key} leg must probe the ${entry.value} scope',
        );
        final dispatch = steps.firstWhere(
          (s) => (s['name']?.toString() ?? '').startsWith('Dispatch build-'),
        );
        expect(
          dispatch['if'].toString(),
          contains("steps.scope-gate.outputs.skip != 'true'"),
          reason: '${entry.key} dispatch must be gated on the probe',
        );
      }
    });
  });
}
