// Copyright (c) 2026, the Flutter Agent Harness authors.
// Pure regression pin for the issue #2260 start-tag canonical form.
//
// The bug is DATE-dependent: `ps` pads the day-of-month field, so on
// days 1-9 every raw `lstart` form carries an inner double space between
// month and day (`Tue Dec  1 01:11:19 2026`). The whitespace-collapsed
// table parsers never show that padding, so a producer that leaks it
// byte-mismatches its own table row — and every manifest entry recorded
// on a single-digit day reads as a recycled pid at boot (or fails the
// bash_job stop-path identity check). The CI red only surfaces on the
// 1st-9th of a month, so this file pins the canonical form directly,
// independent of the day the suite happens to run on.
import 'package:flutter_agent_harness/src/env/process_probe_io.dart';
import 'package:test/test.dart';

void main() {
  group('canonicalStartTag (issue #2260)', () {
    test('collapses the padded single-digit-day form (Dec  1)', () {
      expect(
        canonicalStartTag('Tue Dec  1 01:11:19 2026'),
        'Tue Dec 1 01:11:19 2026',
      );
    });

    test('leaves the two-digit-day form byte-identical (Dec 31)', () {
      const raw = 'Wed Dec 31 23:59:59 2026';
      expect(canonicalStartTag(raw), raw);
    });

    test('trims the right-aligned single-pid column padding', () {
      expect(
        canonicalStartTag('   Tue Dec  1 01:11:19 2026  '),
        'Tue Dec 1 01:11:19 2026',
      );
    });

    test('both day forms parse to the same instant after collapsing', () {
      final padded = canonicalStartTag('Tue Dec  1 01:11:19 2026');
      final plain = canonicalStartTag('Tue Dec 1 01:11:19 2026');
      expect(padded, plain);
      expect(tryParseLstart(padded), tryParseLstart(plain));
    });

    test('every producer form byte-matches the table-parser form', () {
      // processDetailTableSnapshot splits each row on \s+ and joins the
      // five lstart words with single spaces — the canonical form must be
      // a fixed point of that round-trip for BOTH date shapes, or the
      // producer and parser disagree again.
      for (final raw in [
        'Tue Dec  1 01:11:19 2026',
        'Wed Dec 31 23:59:59 2026',
        'Mon Nov 16 10:00:00 2026',
      ]) {
        final canonical = canonicalStartTag(raw);
        final tableForm = canonical.split(RegExp(r'\s+')).join(' ');
        expect(canonical, tableForm, reason: raw);
      }
    });
  });
}
