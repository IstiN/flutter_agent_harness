import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('parseCompactionEnvOverrides (gh-2582 AC2)', () {
    test('absent vars → null (byte-identical legacy behavior)', () {
      expect(parseCompactionEnvOverrides(const {}), isNull);
      expect(
        parseCompactionEnvOverrides({
          'FA_PROVIDERS_QUEUE': '[{"provider_type":"zai"}]',
          'PATH': '/usr/bin',
        }),
        isNull,
      );
    });

    test('each knob parses from its own var', () {
      final tuning = parseCompactionEnvOverrides(const {
        'FA_COMPACTION__SOFT_RATIO': '0.3',
        'FA_COMPACTION__TRIGGER_RATIO': '0.4',
        'FA_COMPACTION__KEEP_RECENT_TOKENS': '30000',
        'FA_COMPACTION__HANDOVER__MAX_TOKENS': '4096',
        'FA_COMPACTION__HANDOVER__HYSTERESIS_TURNS': '5',
      })!;
      expect(tuning.softRatio, 0.3);
      expect(tuning.triggerRatio, 0.4);
      expect(tuning.keepRecentTokens, 30000);
      expect(tuning.handOverMaxTokens, 4096);
      expect(tuning.handOverHysteresisTurns, 5);
      expect(tuning.isNotEmpty, isTrue);
    });

    test('reserveTokens spells the trigger line without the ratio', () {
      final tuning = parseCompactionEnvOverrides(const {
        'FA_COMPACTION__RESERVE_TOKENS': '50000',
        'FA_COMPACTION__SOFT_RATIO': '0.3',
      })!;
      expect(tuning.reserveTokens, 50000);
      expect(tuning.triggerRatio, isNull);
    });

    test('a ratio outside (0,1) fails naming the env var and the range', () {
      for (final pair in const {
        'FA_COMPACTION__SOFT_RATIO': ('1.5', 'softRatio'),
        'FA_COMPACTION__TRIGGER_RATIO': ('0', 'triggerRatio'),
      }.entries) {
        expect(
          () => parseCompactionEnvOverrides({pair.key: pair.value.$1}),
          throwsA(
            isA<ConfigException>()
                .having((e) => e.message, 'message', contains(pair.key))
                .having(
                  (e) => e.message,
                  'range hint',
                  contains('strictly between 0 and 1'),
                ),
          ),
          reason: '${pair.key}=${pair.value.$1}',
        );
      }
    });

    test('a non-numeric or non-positive token fails naming the env var', () {
      expect(
        () => parseCompactionEnvOverrides({
          'FA_COMPACTION__KEEP_RECENT_TOKENS': 'lots',
        }),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('FA_COMPACTION__KEEP_RECENT_TOKENS'),
          ),
        ),
      );
      expect(
        () => parseCompactionEnvOverrides({
          'FA_COMPACTION__HANDOVER__MAX_TOKENS': '0',
        }),
        throwsA(isA<ConfigException>()),
      );
    });

    test('triggerRatio + reserveTokens together is a strict error', () {
      expect(
        () => parseCompactionEnvOverrides(const {
          'FA_COMPACTION__TRIGGER_RATIO': '0.4',
          'FA_COMPACTION__RESERVE_TOKENS': '50000',
        }),
        throwsA(isA<ConfigException>()),
      );
    });

    test('an unknown FA_COMPACTION__* var is a strict boot error', () {
      expect(
        () => parseCompactionEnvOverrides({
          'FA_COMPACTION__SOFT_RATION': '0.3',
        }),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('FA_COMPACTION__SOFT_RATION'),
          ),
        ),
      );
    });

    test('empty value counts as unset (shells export empties)', () {
      expect(
        parseCompactionEnvOverrides({'FA_COMPACTION__SOFT_RATIO': ''}),
        isNull,
      );
    });

    test('the setVars report names every env var the boot reads', () {
      final report = compactionEnvOverridesReport(const {
        'FA_COMPACTION__SOFT_RATIO': '0.3',
        'FA_COMPACTION__HANDOVER__HYSTERESIS_TURNS': '7',
      });
      expect(report, contains('FA_COMPACTION__SOFT_RATIO=0.3'));
      expect(
        report,
        contains('FA_COMPACTION__HANDOVER__HYSTERESIS_TURNS=7'),
      );
      expect(compactionEnvOverridesReport(const {}), isEmpty);
    });
  });
}
