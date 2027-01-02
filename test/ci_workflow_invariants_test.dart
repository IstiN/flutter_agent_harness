// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-2893 — REG-1 (+ REG-4): workflow-YAML invariants of the
/// green-recovery reconciler and the infra-or-queue routing. Static
/// shape asserts (the repo's workflow-guard pattern — there is no
/// Actions runtime in the gate, so the shape IS the behavior).
///
/// Pinned here:
///   REG-1a the `ci-green-reconcile` job exists in ci.yml, carries
///          `issues: write`, arms on push (main or v* tag) ONLY — never
///          on PR/schedule/dispatch — and is sequenced after
///          ci-red-report;
///   REG-1b build-macos.yml / build-windows.yml carry the child
///          `ci-green-reconcile` job, success-armed + scope-gated (the
///          gh-2872 W-6 contract shape), with `issues: write`;
///   REG-1c the reconciler and its wiring never `eval` untrusted fields
///          (CWE-78 injection invariant, gh-2872 §3 carried forward);
///   REG-1d ALL gh-2872 ci-red-gate outputs are preserved (blocked,
///          blocked_scopes, `blocked_<scope>` ×8, publish_fail_closed,
///          blockers) — the reconciler extends the breaker, never
///          rewires it;
///   REG-4  (AC4 wiring) ci-red-report consumes
///          `ci_red_scopes.sh classify-failures`: infra-or-queue trains
///          file/update with `ci-red:infra` + `agent:skip` and NO
///          ai-teammate assignee; code-defect trains file UNASSIGNED with
///          `needs-triage` and route assignment through
///          scripts/issue_assign_if_confirmed.sh (gh-3223 filing contract:
///          create is never assigned; a confirming red train re-assigns
///          through the gate).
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

bool _hasIssuesWrite(YamlMap job) =>
    ((job['permissions'] as YamlMap?)?['issues'] ?? '').toString() == 'write';

void main() {
  group('REG-1a — ci.yml ci-green-reconcile job shape', () {
    final jobs = jobsOf('.github/workflows/ci.yml');
    final job = jobs['ci-green-reconcile'] as YamlMap?;

    test('exists, best-effort, issues: write', () {
      expect(job, isNotNull, reason: 'the ci-green-reconcile job must exist');
      expect(job!['timeout-minutes'], 5);
      expect(
        job['continue-on-error'].toString(),
        'true',
        reason:
            'reconciliation is best-effort (E3) and must never redden '
            'a green train',
      );
      expect(_hasIssuesWrite(job), isTrue, reason: 'auto-close needs write');
    });

    test('arms on push (main or v* tag) ONLY', () {
      final ifText = job!['if'].toString();
      expect(ifText, contains("github.event_name == 'push'"));
      expect(ifText, contains("refs/heads/main"));
      expect(ifText, contains("startsWith(github.ref, 'refs/tags/v')"));
      expect(
        ifText.contains('pull_request') ||
            ifText.contains('schedule') ||
            ifText.contains('workflow_dispatch'),
        isFalse,
        reason: 'PR validation and schedule ticks never reconcile',
      );
    });

    test('is sequenced after ci-red-report and runs the script', () {
      expect(
        needsOf(job!),
        contains('ci-red-report'),
        reason:
            'reconcile evaluates recency AFTER the same-run report '
            'comment landed (the strict start-time compare keeps it '
            'conservative)',
      );
      final runBlocks = (job['steps'] as YamlList)
          .map((s) => (s as YamlMap)['run']?.toString() ?? '')
          .where((r) => r.isNotEmpty);
      expect(
        runBlocks.any((r) => r.contains('scripts/ci_red_reconcile.sh')),
        isTrue,
        reason: 'the job must run scripts/ci_red_reconcile.sh',
      );
    });
  });

  group('REG-1b — build workflow child reconcilers', () {
    test('build-macos.yml: success-armed, scope-gated, issues: write', () {
      final jobs = jobsOf('.github/workflows/build-macos.yml');
      final job = jobs['ci-green-reconcile'] as YamlMap?;
      expect(job, isNotNull, reason: 'build-macos must carry the reconciler');
      expect(_hasIssuesWrite(job!), isTrue);
      final needs = needsOf(job);
      expect(needs, contains('build-macos'));
      expect(needs, contains('ci-red-gate'));
      final ifText = job['if'].toString();
      expect(ifText, contains('success()'));
      expect(
        ifText,
        contains("needs.ci-red-gate.outputs.blocked_macos != 'true'"),
      );
    });

    test('build-windows.yml: success-armed, scope-gated, issues: write', () {
      final jobs = jobsOf('.github/workflows/build-windows.yml');
      final job = jobs['ci-green-reconcile'] as YamlMap?;
      expect(job, isNotNull, reason: 'build-windows must carry the reconciler');
      expect(_hasIssuesWrite(job!), isTrue);
      final needs = needsOf(job);
      expect(needs, contains('build-windows'));
      expect(needs, contains('ci-red-gate'));
      final ifText = job['if'].toString();
      expect(ifText, contains('success()'));
      expect(
        ifText,
        contains("needs.ci-red-gate.outputs.blocked_windows != 'true'"),
      );
    });
  });

  group('REG-1c — no eval of untrusted fields (CWE-78 invariant)', () {
    test('the reconciler + breaker scripts never eval', () {
      for (final script in <String>[
        'scripts/ci_red_reconcile.sh',
        'scripts/ci_red_gate.sh',
        'scripts/ci_red_scopes.sh',
      ]) {
        for (final line in read(script).split('\n')) {
          // strip comments first — the invariant is about CODE, and the
          // scripts document it in prose ("never eval")
          final code = line.replaceFirst(RegExp(r'#.*$'), '');
          expect(
            RegExp(r'\beval\b').hasMatch(code),
            isFalse,
            reason: '$script must never eval: $line',
          );
        }
      }
    });

    test('the ci-green-reconcile + ci-red-report run blocks never eval', () {
      final ciRaw = read('.github/workflows/ci.yml');
      final start = ciRaw.indexOf('ci-green-reconcile:');
      final reportStart = ciRaw.indexOf('ci-red-report:');
      expect(start, greaterThan(0));
      final block = ciRaw.substring(
        start,
        ciRaw.length, // the reconciler is the terminal job
      );
      expect(
        RegExp(r'\beval\b').hasMatch(block),
        isFalse,
        reason: 'the ci-green-reconcile run block must never eval',
      );
      expect(reportStart, greaterThan(0));
      final reportBlock = ciRaw.substring(reportStart, start);
      expect(
        RegExp(r'\beval\b').hasMatch(reportBlock),
        isFalse,
        reason: 'the ci-red-report run block must never eval',
      );
    });
  });

  group('REG-1d — gh-2872 ci-red-gate outputs preserved', () {
    test('every gh-2872 output key survives next to the reconciler', () {
      final jobs = jobsOf('.github/workflows/ci.yml');
      final gate = jobs['ci-red-gate'] as YamlMap?;
      expect(gate, isNotNull, reason: 'the gh-2872 gate must survive');
      final outputs = (gate!['outputs'] as YamlMap).keys.toSet();
      for (final key in <String>[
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
        expect(outputs, contains(key), reason: 'gate output $key must stay');
      }
    });
  });

  group('REG-4 — ci-red-report consumes the classifier (AC4 wiring)', () {
    final ciRaw = read('.github/workflows/ci.yml');
    final start = ciRaw.indexOf('ci-red-report:');
    final end = ciRaw.indexOf('ci-green-reconcile:');
    final block = ciRaw.substring(start, end);

    test('routes through classify-failures', () {
      expect(block, contains('classify-failures'));
      expect(block, contains("routing_class"));
    });

    test(
      'infra-or-queue files with ci-red:infra + agent:skip, NO assignee',
      () {
        final marker = "routing_class\" = 'infra-or-queue' ]";
        expect(
          block.indexOf(marker),
          greaterThan(0),
          reason: 'infra branch must exist',
        );
        // the step tests the class three times (routing_line, the
        // existing-issue update path, the create path) — take the branch
        // that actually CREATES the issue
        var from = 0;
        var infraCreate = '';
        while (true) {
          final idx = block.indexOf(marker, from);
          if (idx < 0) break;
          final elseIdx = block.indexOf('else', idx);
          final candidate = block.substring(
            idx,
            elseIdx < 0 ? block.length : elseIdx,
          );
          if (candidate.contains('gh issue create')) {
            infraCreate = candidate;
            break;
          }
          from = idx + marker.length;
        }
        expect(
          infraCreate,
          isNotEmpty,
          reason: 'the infra create branch must exist',
        );
        expect(infraCreate, contains('--label ci-red:infra'));
        expect(infraCreate, contains('--label agent:skip'));
        expect(
          infraCreate,
          isNot(contains('--assignee')),
          reason: 'infra-or-queue never assigns ai-teammate (AC4)',
        );
      },
    );

    test('code-defect files UNASSIGNED (gh-3223): needs-triage at create, '
        'no ai-teammate', () {
      // gh-3223 filing contract: no auto-filer hands a fresh issue to the
      // factory at create time — the ci-red create carries needs-triage and
      // the confirmation gate decides the assignee.
      // the code-defect create is the LAST `gh issue create` in the block
      // (the first is the infra-or-queue branch)
      final createIdx = block.lastIndexOf(
        'gh issue create --repo "\$REPO" --title "\$title"',
      );
      final createLine = block
          .substring(createIdx)
          .split('\n')
          .take(6)
          .join('\n');
      expect(
        createLine,
        contains('--label bug --label ci-red --label needs-triage'),
        reason: createLine,
      );
      expect(
        createLine,
        isNot(contains('--assignee')),
        reason: 'gh-3223: never assign at create — $createLine',
      );
      expect(
        block,
        contains('issue_assign_if_confirmed.sh'),
        reason: 'assignment must route through the gh-3223 confirmation gate',
      );
      expect(
        block,
        contains('--reason confirm'),
        reason: 'a confirming red train re-assigns through the gate',
      );
    });

    test('REG-5 (gh-2893 review 🚨): the rows jq carries `c: .conclusion` — '
        'the cancelled-with-zero-failed-steps infra rule must be reachable '
        'from the production feed', () {
      final rowsLine = block
          .split('\n')
          .firstWhere((l) => l.contains('{n: .name'))
          .trim();
      expect(
        rowsLine,
        contains('c: .conclusion'),
        reason:
            'classify-failures needs the conclusion to route '
            '[cancelled] timeout rows as infra-or-queue (AC4)',
      );
    });

    test('REG-5 (gh-2893 review 🚨): rows are piped to classify-failures via '
        'STDIN — the dispatcher must keep reading stdin (drift guard)', () {
      expect(
        block,
        contains(
          r'''routing=$(printf '%s' "$rows" | bash scripts/ci_red_scopes.sh classify-failures)''',
        ),
        reason:
            'the stdin contract is what UT-4e pins on the script '
            'side — neither end may drift back to argument-only',
      );
    });
  });
}
