// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// gh-2565 (the v1.0.815 run 46612957501 class): `install-pin-bump` advances
/// the vpinned marker with `gh release upload --clobber` (delete + re-upload
/// of PINNED_VERSION) and then re-runs the fail-closed provenance gate against
/// the public download URL. During GitHub's release-asset propagation window
/// after the re-upload that URL answers 404 — observed >31s on v1.0.815 — so
/// the post-publish retry loop must budget several minutes, not the old
/// 3×10s≈30s, or every slow-propagation bump reds the whole tag train while
/// the marker itself is fine (asset state `uploaded`, URL serves the new tag
/// minutes later). Deliberately text-level asserts (the repo's workflow-shape
/// never-again pattern, same as ci_red_report_release_legs_guard_test.dart):
///   AC1  the post-publish loop exists and retries the gate — a single
///        attempt is not a propagation budget,
///   AC2  the scheduled sleeps total ≥ 180s (v1.0.815 404 window was >31s;
///        budget several multiples of it),
///   AC3  the budget stays inside the job's `timeout-minutes` with margin —
///        the loop must not turn a propagation blip into a hung job,
///   AC4  fail-closed semantics are kept: an exhausted budget still errors
///        (`marker does not verify after publish`) — the budget extension
///        must never degrade into ignore-the-gate.
library;

import 'dart:io';

import 'package:test/test.dart';

final String script = File('scripts/pin_release.sh').readAsStringSync();
final String workflow = File('.github/workflows/ci.yml').readAsStringSync();

/// The post-publish section starts at its numbered banner and ends at the
/// fail-closed error line; everything between is the retry budget.
final RegExp sectionRe = RegExp(
  r'# ── 4\. post-publish.*?^\$retried \|\|.*?$',
  multiLine: true,
  dotAll: true,
);

/// `for delay in 0 10 20 ...` — the sleep schedule of the retry loop.
final RegExp scheduleRe = RegExp(r'for delay in ([\d ]+);? do');

void main() {
  test('AC1 — the post-publish gate retries, and the schedule exists', () {
    final match = sectionRe.firstMatch(script);
    expect(
      match,
      isNotNull,
      reason:
          'post-publish section (banner 4 → '
          r'$retried failure line) not found in scripts/pin_release.sh',
    );
    final schedule = scheduleRe.firstMatch(match!.group(0)!);
    expect(
      schedule,
      isNotNull,
      reason:
          'post-publish loop must walk an '
          'explicit `for delay in …` sleep schedule (gh-2565)',
    );
  });

  test(
    'AC2 — scheduled sleeps total ≥ 180s (covers the observed 404 window)',
    () {
      final schedule = scheduleRe.firstMatch(
        sectionRe.firstMatch(script)!.group(0)!,
      );
      final delays = schedule!
          .group(1)!
          .trim()
          .split(RegExp(r'\s+'))
          .map(int.parse)
          .toList();
      expect(
        delays.length,
        greaterThanOrEqualTo(5),
        reason: 'a propagation budget is several attempts, not one long sleep',
      );
      final total = delays.fold<int>(0, (a, b) => a + b);
      expect(
        total,
        greaterThanOrEqualTo(180),
        reason:
            'v1.0.815 run 46612957501 saw the marker URL 404 for >31s after the '
            'clobber upload; the retry budget must cover it multiples over '
            '(got ${total}s from $delays)',
      );
    },
  );

  test('AC3 — the budget stays minutes-inside install-pin-bump timeout', () {
    final schedule = scheduleRe.firstMatch(
      sectionRe.firstMatch(script)!.group(0)!,
    );
    final total = schedule!
        .group(1)!
        .trim()
        .split(RegExp(r'\s+'))
        .map(int.parse)
        .fold<int>(0, (a, b) => a + b);
    final job = RegExp(
      r'install-pin-bump:\n(?:.*\n)*?    timeout-minutes: (\d+)',
    ).firstMatch(workflow);
    expect(job, isNotNull, reason: 'install-pin-bump must declare a timeout');
    final timeoutMin = int.parse(job!.group(1)!);
    expect(
      total,
      lessThanOrEqualTo(timeoutMin * 60 - 120),
      reason:
          'the sleep budget plus gate runs must fit the ${timeoutMin}m job '
          'timeout with ≥2m margin',
    );
  });

  test('AC4 — an exhausted budget still fails closed', () {
    expect(
      script,
      contains('marker does not verify after publish'),
      reason:
          'the fail-closed error must stay — the fix widens the '
          'budget, never ignores the gate',
    );
  });
}
