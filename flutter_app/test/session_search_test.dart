// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The shared session-search filter (issue #200): `UT-filter` (AC1), the
/// instrumented zero-I/O budget (AC5) and the Unicode folding edge (E5).
/// The function is a pure filter over in-memory rows — no repo, no env.
library;

import 'package:fa/ui/widgets/session_search_field.dart';
import 'package:flutter_test/flutter_test.dart';

/// One row of the test fixture: a plain projection of a session.
class _Row {
  _Row(this.id, {this.title = '', this.cwd, DateTime? updatedAt})
    : updatedAt = updatedAt ?? DateTime(2026, 1, 15, 11, 5);

  final String id;
  final String title;
  final String? cwd;
  final DateTime updatedAt;

  ({String title, String id, String? cwd, DateTime updatedAt}) fields() =>
      (title: title, id: id, cwd: cwd, updatedAt: updatedAt);
}

List<_Row> _search(List<_Row> rows, String query) =>
    rankSessionEntries(rows, query, (r) => r.fields());

/// The AC5 fixture: 500 sessions with a mix of match fields (every third
/// row matches by title, the rest only by id/cwd/timestamp or not at all).
List<_Row> _ac5Rows() => List<_Row>.generate(
  500,
  (i) => _Row(
    'session-$i',
    title: i % 3 == 0 ? 'goal_builder $i' : 'run $i',
    cwd: '/work/project-${i % 7}',
    updatedAt: DateTime(2026, 1, 15, 10 + i % 12, i % 60),
  ),
);

/// Wall-clock elapsed ms of one [body] execution (the real clock).
double _measureMs(void Function() body) {
  final watch = Stopwatch()..start();
  body();
  watch.stop();
  return watch.elapsedMicroseconds / 1000.0;
}

void main() {
  group('sessionSearchRank (UT-filter, AC1)', () {
    final named = _Row('s1', title: 'Goal Builder');
    final byId = _Row('agent-42');
    final byCwd = _Row('s3', cwd: '/work/goal_builder');
    final byStamp = _Row('s4', updatedAt: DateTime(2026, 1, 15, 11, 5));

    test('a display name match ranks first', () {
      expect(
        sessionSearchRank(
          query: 'goal',
          title: 'Goal Builder',
          id: 's1',
          cwd: null,
          updatedAt: named.updatedAt,
        ),
        0,
      );
    });

    test('id, cwd basename and timestamp text match at rank 1', () {
      int rank(_Row r, String q) => sessionSearchRank(
        query: q,
        title: r.title,
        id: r.id,
        cwd: r.cwd,
        updatedAt: r.updatedAt,
      );
      expect(rank(byId, 'agent-42'), 1);
      // The full cwd does NOT match — the basename is the field.
      expect(rank(byCwd, '/work'), -1);
      expect(rank(byCwd, 'goal_builder'), 1);
      // Both timestamp spellings hit: the month-day form and the 24h one.
      expect(rank(byStamp, 'jan 15'), 1);
      expect(rank(byStamp, '11:05'), 1);
    });

    test('a row matches if ANY field does; non-matches hide', () {
      final rows = [named, byId, byCwd, byStamp, _Row('s5')];
      expect(_search(rows, 'goal').map((r) => r.id), ['s1', 's3']);
      expect(_search(rows, 'zzz-nothing'), isEmpty);
    });

    test('matching is case-insensitive and Unicode-aware (E5)', () {
      final cyrillic = _Row('ru', title: 'Сессия Сборки');
      expect(_search([cyrillic], 'СБОРКИ').map((r) => r.id), ['ru']);
      expect(_search([cyrillic], 'сборка'), isEmpty);
      expect(_search([named], 'GOAL BUILDER').map((r) => r.id), ['s1']);
    });

    test('a blank query matches everything and filters nothing', () {
      final rows = [named, byId];
      expect(identical(_search(rows, ''), rows), isTrue);
      expect(identical(_search(rows, '   '), rows), isTrue);
    });
  });

  group('rankSessionEntries', () {
    test('name matches rank first, order inside a tier is stable', () {
      // Both match 'alpha': s-a via title (tier 0), s-b only via cwd
      // (tier 1). The name match surfaces first; s-b and s-c keep their
      // relative order inside tier 1.
      final rows = [
        _Row('s-b', cwd: '/work/alpha'),
        _Row('s-c', cwd: '/work/alpha-team'),
        _Row('s-a', title: 'Alpha'),
      ];
      expect(_search(rows, 'alpha').map((r) => r.id), ['s-a', 's-b', 's-c']);
    });
  });

  group('zero-I/O performance (AC5)', () {
    // The AC5 budget is wall-clock, and wall-clock on a shared CI runner
    // is not a measurement instrument: the single-shot gate red'd the
    // v1.0.859 tag train twice at the same SHA (runs 4810627620: 21.6ms,
    // 48136572483: 24.8ms vs the 16ms budget) on a clean tree while the
    // SAME SHA ran green on a less loaded run (48130697808) — cold JIT
    // plus a contention phase inflating ONE measurement. The wrap gate
    // hardened the same hostile-env class (PR #1785, run 39864427289)
    // into: untimed JIT warm-up, median of 5 timed runs per attempt, min
    // of 3 independent attempt medians — contention can only ADD wall
    // time, so the fastest attempt median approaches the uncontended
    // one, while a genuine constant-factor regression inflates every
    // attempt and still trips. The AC5 gate rides the same rule; the
    // scripted-clock tests below pin it deterministically (gh-1460 style
    // — a verdict is a function of its script, not the host machine).

    /// Median over 5 timed runs of the 500-row filter, 10 untimed JIT
    /// warm-ups first (the wrap gate uses one; a fresh isolate needs
    /// more — see the comment below; the warm-ups run outside the
    /// measure wrapper and never reach a scripted clock).
    double attemptMedianMs(
      List<_Row> rows, {
      double Function(void Function() body)? elapsedMs,
    }) {
      final measure = elapsedMs ?? _measureMs;
      // JIT warm-up: ONE untimed call is not enough in a fresh isolate —
      // the first timed executions still carry compilation churn (the
      // v1.0.859 CI reds measured 21.6ms/24.8ms exactly there, while the
      // steady state is ~1-2ms median, 4.1ms worst observed). Run the
      // filter 10x untimed so the timed runs measure steady state, not
      // the VM (the wrap gate's rule). Warm-up runs outside the measure
      // wrapper — it never reaches a scripted clock, so the scripted
      // verdicts stay deterministic.
      for (var i = 0; i < 10; i++) {
        _search(rows, 'goal_builder');
      }
      expect(_search(rows, 'goal_builder'), isNotEmpty); // untimed
      final times = List<double>.filled(5, 0);
      for (var i = 0; i < times.length; i++) {
        times[i] = measure(() => _search(rows, 'goal_builder'));
      }
      times.sort();
      return times[times.length ~/ 2];
    }

    double budgetGateMs(
      List<_Row> rows, {
      double Function(void Function() body)? elapsedMs,
    }) {
      var best = double.infinity;
      for (var attempt = 0; attempt < 3; attempt++) {
        final median = attemptMedianMs(rows, elapsedMs: elapsedMs);
        if (median < best) best = median;
      }
      return best;
    }

    test(
      '500 sessions filter in under one frame (16 ms, best-of-3 medians, warm VM)',
      () {
        final best = budgetGateMs(_ac5Rows());
        expect(
          best,
          lessThan(16.0),
          reason:
              'the 500-row AC5 filter took ${best.toStringAsFixed(1)}ms '
              '(best of 3 attempt medians, budget 16ms)',
        );
      },
    );

    test(
      'one contended attempt no longer reds the gate (scripted clock, the v1.0.859 CI shape)',
      () {
        // 15 timed runs (3 attempts x 5): attempt 0 fully contended at the
        // 48136572483 measurement (24.8ms per run), attempts 1-2 clean
        // (~2ms). The single-shot gate saw the contended value and failed;
        // min-of-3 sees 2.0ms.
        final script = [
          ...List<double>.filled(5, 24.8),
          ...List<double>.filled(10, 2.0),
        ];
        var call = 0;
        double scripted(void Function() body) {
          body();
          return script[call++];
        }

        expect(budgetGateMs(_ac5Rows(), elapsedMs: scripted), lessThan(16.0));
      },
    );

    test('a genuine regression still trips the budget (scripted clock)', () {
      // Every attempt inflated (the 24.8ms measurement as reality):
      // min-of-3 must still fail — the budget stays meaningful.
      final script = List<double>.filled(15, 24.8);
      var call = 0;
      double scripted(void Function() body) {
        body();
        return script[call++];
      }

      expect(
        budgetGateMs(_ac5Rows(), elapsedMs: scripted),
        isNot(lessThan(16.0)),
      );
    });

    test(
      '_measureMs reports real milliseconds (scale pin — a 10x unit slip must fail)',
      () {
        // The scripted clocks above inject ms values directly and BYPASS
        // _measureMs, so a unit-conversion slip in the real clock cannot
        // trip them — exactly how a µs/100 slip (10x inflation) once
        // shipped green. Pin the scale against the body's own self-timed
        // duration: within one run, both clocks cover the same wall
        // interval. A µs/100 slip reports 10x (fails); µs/1000 reports
        // ~1x.
        final runs = <({double reportedMs, int selfUs})>[];
        for (var i = 0; i < 3; i++) {
          var selfUs = 0;
          final reportedMs = _measureMs(() {
            final stop = Stopwatch()..start();
            while (stop.elapsedMicroseconds < 500) {}
            selfUs = stop.elapsedMicroseconds;
          });
          runs.add((reportedMs: reportedMs, selfUs: selfUs));
        }
        // Compare each run's clocks AS A PAIR and keep the least-distorted
        // run (the min-of-3 idiom the budget gate above uses). A stalled
        // run — cold shard, GC pause, preempted VM — inflates the OUTER
        // clock only: the µs the VM spends before the inner Stopwatch
        // starts is invisible to selfUs, so a stall looks like clock
        // inflation and tripped this pin on an otherwise-green shard
        // (gh-2715 CI: 2.486ms reported vs 0.501ms self-timed on a cold
        // Flutter shard, on code whose flutter-tests leg was green on the
        // same tree one run earlier). A real µs/100 slip reports ~10x on
        // EVERY run, so min-of-3 still fails.
        final best = runs.reduce(
          (a, b) => a.reportedMs <= b.reportedMs ? a : b,
        );
        expect(
          best.reportedMs * 1000,
          inInclusiveRange(best.selfUs ~/ 3, best.selfUs * 3),
          reason:
              '_measureMs returned ${best.reportedMs.toStringAsFixed(3)}ms for '
              'a body that self-timed ${(best.selfUs / 1000.0).toStringAsFixed(3)}ms '
              '— the µs→ms conversion is off',
        );
      },
    );
  });
}
