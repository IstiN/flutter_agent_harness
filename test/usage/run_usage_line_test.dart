// gh-2632 — the per-leg `token usage:` exit line: the pure meter and line
// builder. The CLI wiring tests (headless exit, abort, no-usage provider,
// compaction counter) live in test/cli/agent_cli_run_usage_test.dart.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

Usage usage({int input = 0, int output = 0, int cacheRead = 0}) => Usage(
  input: input,
  output: output,
  cacheRead: cacheRead,
  cacheWrite: 0,
  totalTokens: input + output + cacheRead,
  cost: const UsageCost(),
);

void main() {
  group('RunUsageMeter', () {
    test('sums a scripted multi-turn sequence into the reported fields', () {
      final meter = RunUsageMeter()
        ..addTurn(usage(input: 100, output: 50, cacheRead: 900))
        ..addTurn(usage(input: 30, output: 20, cacheRead: 1000));

      expect(meter.requests, 2);
      expect(meter.line().contains('input=130'), isTrue);
      expect(meter.line().contains('inputCached=1900'), isTrue);
      expect(meter.line().contains('output=70'), isTrue);
    });

    test('turns without provider usage count as requests, never as tokens', () {
      final meter = RunUsageMeter()
        ..addTurn(usage(input: 100, output: 50))
        ..addTurn(Usage.zero)
        ..addTurn(Usage.zero);

      expect(meter.requests, 3);
      final line = meter.line();
      expect(line.contains('input=100'), isTrue);
      expect(line.contains('output=50'), isTrue);
      // The unreported turns fabricate nothing: no zero-token claim rides
      // on a provider that reports nothing (the sum stays the reported
      // turns' sum).
      expect(line.contains('input=130'), isFalse);
    });

    test('an all-unreported leg prints unknown fields, not zeros', () {
      final meter = RunUsageMeter()
        ..addTurn(Usage.zero)
        ..addTurn(Usage.zero);

      final line = meter.line();
      expect(line.contains('input=unknown'), isTrue);
      expect(line.contains('inputCached=unknown'), isTrue);
      expect(line.contains('output=unknown'), isTrue);
      expect(line.contains('=0 '), isFalse, reason: 'no zeros-as-data');
    });

    test('counts compaction events', () {
      final meter = RunUsageMeter()
        ..countCompaction()
        ..countCompaction();
      expect(meter.compactions, 2);
      expect(meter.line().contains('compactions=2'), isTrue);
    });

    test('zero compactions are real data and print as 0', () {
      expect(RunUsageMeter().line().contains('compactions=0'), isTrue);
    });
  });

  group('tokenUsageLine', () {
    test('matches the documented example shape exactly', () {
      final line = tokenUsageLine(
        requests: 1453,
        input: 456000,
        inputCached: 251000,
        output: 89000,
        compactions: 6,
        elapsed: const Duration(hours: 4, minutes: 12),
      );
      expect(
        line,
        'token usage: requests=1453 input=456000 inputCached=251000 '
        'output=89000 compactions=6 duration=4h12m',
      );
    });

    test('single line, stable prefix (the factory grep fixture, AC5)', () {
      final line = tokenUsageLine(
        requests: 12,
        compactions: 0,
        elapsed: const Duration(seconds: 45),
      );
      expect(line.startsWith('token usage: '), isTrue);
      expect(line.contains('\n'), isFalse);
      expect(
        line,
        'token usage: requests=12 input=unknown inputCached=unknown '
        'output=unknown compactions=0 duration=45.0s',
      );
    });

    test(
      'duration reuses the compaction pass format (2m05s under an hour)',
      () {
        final line = tokenUsageLine(
          requests: 1,
          input: 1,
          inputCached: 0,
          output: 1,
          compactions: 0,
          elapsed: const Duration(minutes: 2, seconds: 5),
        );
        expect(line.endsWith('duration=2m05s'), isTrue);
      },
    );

    test('reported legs print real zeros (a provider with no cache reads)', () {
      final line = tokenUsageLine(
        requests: 3,
        input: 900,
        inputCached: 0,
        output: 120,
        compactions: 1,
      );
      expect(line.contains('inputCached=0'), isTrue);
      expect(line.contains('unknown'), isFalse);
    });
  });
}
