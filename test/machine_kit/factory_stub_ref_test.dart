// Guard: the machine-loop stubs track the FACTORY HOME
// (dmtools-agentic-workflows) at main — always-latest policy (owner
// directive 2026-10-04: awf fixes go live on merge; pushes are
// review-gated) — and ALL FIVE stubs carry the SAME ref (teammate, SM,
// merge, kicker and merge-trigger must never skew apart — the SM
// dispatches the teammate workflow, the event-driven merge fast path
// runs mergeBot.js from the tracked pack, the kicker re-arms the SM and
// head-completeness; a stale leg silently misses pack fixes). The
// ENGINE (dmtools-agents: packs + factory code) is pinned separately:
// ai-teammate passes factory_ref; sm/merge resolve the engine from
// releases via vars (latest default).
//
// Ported from epam/dmtools-dart (test/machine_kit/factory_stub_ref_test.dart)
// minus the submodule cross-check: fa pins the factory ref directly, there
// is no `agents` submodule here.
import 'dart:io';

import 'package:test/test.dart';

void main() {
  final teammate = File('.github/workflows/ai-teammate.yml').readAsStringSync();
  final sm = File('.github/workflows/machine-sm.yml').readAsStringSync();
  // Third stub (pr-1076 review: machine-merge.yml skewed to an older pin
  // while teammate+SM were flipped — the #568 fix never reached the
  // event-driven merge leg). Guarded in the same lockstep from now on.
  final merge = File('.github/workflows/machine-merge.yml').readAsStringSync();
  // Fourth/fifth stubs (pr-1222 review): sm-kicker.yml was only grepped
  // by sm_kicker_test.dart (any ref after `@` passed) and merge-trigger.yml
  // was read by no test at all — while being the highest-privilege leg
  // (workflow_run-triggered, contents: write). Under the always-latest
  // policy the regression to catch is exactly "one leg re-pinned to a
  // stale SHA or a random ref while the rest track main".
  final kicker = File('.github/workflows/sm-kicker.yml').readAsStringSync();
  final mergeTrigger = File(
    '.github/workflows/merge-trigger.yml',
  ).readAsStringSync();

  /// Every machine-loop stub -> the factory workflow it calls. New stubs
  /// MUST be added here: the lockstep, factory_ref-echo and per-callee
  /// secrets checks below iterate these maps, so an unlisted stub escapes
  /// all checks.
  final stubs = <String, (String, String)>{
    'ai-teammate.yml': (teammate, 'factory-teammate.yml'),
    'machine-sm.yml': (sm, 'factory-sm.yml'),
    'machine-merge.yml': (merge, 'factory-merge.yml'),
    'sm-kicker.yml': (kicker, 'factory-sm-kicker.yml'),
    'merge-trigger.yml': (mergeTrigger, 'factory-merge-trigger.yml'),
  };

  /// Stubs whose factory DECLARES SOURCE_GITHUB_TOKEN as a required named
  /// secret — `secrets: inherit` fails required-secret validation at call
  /// time there (live bisect: inherit => startup failure, explicit =>
  /// green). The kicker declares no secrets at all (github.token only)
  /// and factory-merge-trigger declares none either, documenting
  /// `secrets: inherit` as the PAT passthrough instead — the rule is
  /// per-callee, asserted below.
  final explicitSecretStubs = <String, String>{
    'ai-teammate.yml': teammate,
    'machine-sm.yml': sm,
    'machine-merge.yml': merge,
  };

  String? pinnedRef(String yaml, String workflowFile) {
    final usesLine = yaml
        .split('\n')
        .firstWhere(
          (l) => l.contains(
            'dmtools-agentic-workflows/.github/workflows/$workflowFile@',
          ),
          orElse: () => '',
        );
    if (!usesLine.contains('@')) return null;
    final ref = usesLine.trim().split('@').last;
    // Exactly 'main' (always-latest) — never a stale SHA, never a
    // random branch/tag ref.
    return ref;
  }

  for (final entry in stubs.entries) {
    test('${entry.key} tracks ${entry.value.$2} at main '
        '(always-latest policy)', () {
      final ref = pinnedRef(entry.value.$1, entry.value.$2);
      expect(ref, isNotNull, reason: 'uses: line with @main not found');
      expect(
        ref == 'main',
        isTrue,
        reason:
            'ref "$ref" is not main — a re-pinned SHA would freeze the '
            'loop off awf fixes (policy: review-gated always-latest)',
      );
    });
  }

  test('all five stubs track the SAME factory ref (teammate, SM, merge, '
      'kicker and merge-trigger in lockstep)', () {
    final refs = stubs.values
        .map((s) => pinnedRef(s.$1, s.$2))
        .toList(growable: false);
    for (var i = 1; i < refs.length; i++) {
      expect(
        refs[i],
        refs[0],
        reason:
            '${stubs.keys.elementAt(i)} and ${stubs.keys.first} factories '
            'must not skew apart: the legs dispatch and merge against '
            'each other expecting the reviewed contract — a stale stub '
            'silently misses pack fixes (live: pr-1076, the #568 '
            'workspace fix shipped to teammate+SM only)',
      );
    }
  });

  test('engine pin: NO wrapper passes factory_ref (AW resolves the engine '
      'from releases; the input is gone from the factory contract)', () {
    // Absence-contract since fa#1657 (2026-10-16): the fa wrapper stopped
    // passing factory_ref — the factory resolves the engine from
    // dmtools-agents releases via vars (latest default), same as sm/merge.
    // The historical 40-hex pin died with the factory_ref input removal
    // (awf#41/#42); the optional no-op (awf#44) is transitional only.
    for (final entry in {
      'ai-teammate.yml': teammate,
      'machine-sm.yml': sm,
      'machine-merge.yml': merge,
    }.entries) {
      expect(
        entry.value.contains('factory_ref:'),
        isFalse,
        reason:
            '${entry.key}: must not pass factory_ref — the engine '
            'resolves from dmtools-agents releases via vars '
            '(latest default)',
      );
    }
  });

  test('secrets are mapped explicitly, not inherited '
      '(required-secret validation rejects inherit)', () {
    for (final entry in explicitSecretStubs.entries) {
      expect(
        entry.value.contains(
          'SOURCE_GITHUB_TOKEN: \${{ secrets.SOURCE_GITHUB_TOKEN }}',
        ),
        isTrue,
        reason: '${entry.key}: SOURCE_GITHUB_TOKEN must be mapped explicitly',
      );
      // No NON-comment line carries `secrets: inherit` (the factory docs
      // mention it in comments; only real YAML would break validation).
      final inheritLine = entry.value
          .split('\n')
          .any((l) => l.trimLeft().startsWith('secrets: inherit'));
      expect(
        inheritLine,
        isFalse,
        reason: '${entry.key} must not use secrets: inherit',
      );
    }
  });

  test('per-callee secrets policy: merge-trigger inherits (factory '
      'documents inherit as the PAT passthrough; it declares no secrets), '
      'the kicker carries no secrets block at all', () {
    final inheritLine = mergeTrigger
        .split('\n')
        .any((l) => l.trimLeft().startsWith('secrets: inherit'));
    expect(
      inheritLine,
      isTrue,
      reason:
          'merge-trigger.yml: factory-merge-trigger declares no secrets '
          'and documents `secrets: inherit` as the PAT passthrough '
          '(GH_TOKEN falls back to github.token) — do NOT "fix" this to '
          'an explicit mapping: mapping a secret the callee does not '
          'declare is rejected at call time on the legs above, and '
          'dropping inherit would strand a configured PAT_TOKEN',
    );
    expect(
      kicker.contains('secrets:'),
      isFalse,
      reason:
          'sm-kicker.yml: factory-sm-kicker declares no secrets and runs '
          'on github.token — the stub must not grow a secrets block',
    );
  });

  test('assignment gate: the loop starts when a human ASSIGNS an issue to '
      'ai-teammate (assignee filter on issues, author filter on PRs)', () {
    expect(
      teammate.contains(
        "contains(github.event.issue.assignees.*.login, 'ai-teammate')",
      ),
      isTrue,
      reason: 'issues trigger must key on the ASSIGNEE, not the author',
    );
    expect(
      teammate.contains('types: [assigned]'),
      isTrue,
      reason:
          '`labeled` removed 2026-10-01 (echo twins, dmd gh-317/318): '
          'label echoes queued duplicate runs behind the per-issue '
          'concurrency group; legs are dispatch-only now',
    );
    expect(
      teammate.contains('types: [assigned, labeled]'),
      isFalse,
      reason: 'the labeled trigger must not come back (echo-twin class)',
    );
    expect(
      teammate.contains('pull_request:'),
      isFalse,
      reason:
          'no PR trigger: pull_request runs startup-failed (PRs #624/'
          '#625) and the loop drives review via SM ticks + issue labels',
    );
    expect(
      teammate.contains("github.event_name == 'workflow_dispatch')") ||
          teammate.contains("|| github.event_name == 'workflow_dispatch'"),
      isTrue,
      reason:
          'dispatch runs must reach the factory even with empty gate '
          'outputs (inputs carry the target) — the gh-623 skip bug',
    );
    expect(
      teammate.contains("github.event.issue.user.login == 'ai-teammate'"),
      isFalse,
      reason: 'the old author filter must not linger',
    );
  });

  // gh-2463 (run 46180742541): the SM's conflict-rework dispatch rode BOTH
  // anchors (issue=2463 AND pr=2467) and the factory's input guard red'ed
  // the leg in 8s — "both issue (2463) and pr (2467) given — exactly one
  // anchor allowed". The callee's contract is exactly ONE anchor; the
  // caller must enforce that exclusivity: a PR-anchored dispatch (#687)
  // drops the issue anchor instead of forwarding both.
  test('factory anchors are exclusive — a pr-anchored dispatch drops the '
      'issue anchor', () {
    final withBlock = teammate.substring(
      teammate.indexOf('factory-teammate.yml@main'),
      teammate.indexOf('    secrets:'),
    );
    final issueLine = withBlock
        .split('\n')
        .firstWhere((l) => l.trim().startsWith('issue:'));
    final prLine = withBlock
        .split('\n')
        .firstWhere((l) => l.trim().startsWith('pr:'));
    // The issue anchor expression must yield '' whenever inputs.pr carries
    // the target — never forward both.
    expect(
      issueLine,
      contains("github.event.inputs.pr != '' && ''"),
      reason:
          'issue: must resolve empty on PR-anchored dispatches '
          '(exactly-one-anchor contract); line: $issueLine',
    );
    expect(prLine, contains("github.event.inputs.pr || ''"));
  });
}
