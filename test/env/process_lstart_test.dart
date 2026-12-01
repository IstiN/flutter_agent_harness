import 'package:test/test.dart';

import 'package:flutter_agent_harness/src/env/process_lstart.dart';

void main() {
  group('canonicalLstartTag', () {
    test('collapses the ps single-digit-day padding (days 1-9)', () {
      // ps prints "Dec  1" (two spaces) for single-digit days; the table
      // parser re-joins columns with single spaces. The raw tag and the
      // table value must still byte-match, or the pid-reuse guard reads
      // every recorded entry as a recycled stranger on days 1-9.
      expect(
        canonicalLstartTag('Tue Dec  1 04:08:29 2026'),
        'Tue Dec 1 04:08:29 2026',
      );
    });

    test('trims the single-pid column padding', () {
      expect(
        canonicalLstartTag('  Mon Nov 30 23:59:01 2026  '),
        'Mon Nov 30 23:59:01 2026',
      );
    });

    test('leaves an already canonical two-digit-day tag untouched', () {
      const tag = 'Mon Nov 16 10:00:00 2026';
      expect(canonicalLstartTag(tag), tag);
    });

    test('a canonical padded-day tag still parses', () {
      final parsed = tryParseLstart(canonicalLstartTag('Tue Dec  1 04:08:29 2026'));
      expect(parsed, DateTime(2026, 12, 1, 4, 8, 29));
    });

    test('producer and table shapes agree on a single-digit day', () {
      // Simulates `ps -o lstart= -p <pid>` (raw padded) vs the
      // `ps -ax -o pid=,lstart=` row split/join path.
      const rawSinglePid = 'Tue Dec  1 04:08:29 2026';
      final tableLstart = '  4242 Tue Dec  1 04:08:29 2026'
          .trim()
          .split(RegExp(r'\s+'))
          .sublist(1, 6)
          .join(' ');
      expect(canonicalLstartTag(rawSinglePid), tableLstart);
    });
  });
}
