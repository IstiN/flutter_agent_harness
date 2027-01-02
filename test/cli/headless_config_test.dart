/// Unit tests for the headless run-lifecycle config and drain policy
/// (gh-1459): the `headless:` yaml section, the pure drain decision
/// (active jobs → drain; none → exit; ceiling exceeded → detach), and the
/// pure liveness-steer decision (ask #4: one notice per quiet-threshold
/// crossing, skipped when the model probed the job since the last one).
library;

import 'package:flutter_agent_harness/src/agent/message_cap.dart'
    show kMessageCapDefaultMargin;
import 'package:flutter_agent_harness/src/cli/headless_config.dart';
import 'package:flutter_agent_harness/src/exceptions.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  group('HeadlessConfig', () {
    test('default drain ceiling is 30 minutes', () {
      const config = HeadlessConfig();
      expect(config.shellJobDrainMs, 30 * 60 * 1000);
      expect(defaultShellJobDrainMs, 30 * 60 * 1000);
    });

    test('fromYaml(null) keeps defaults', () {
      expect(HeadlessConfig.fromYaml(null).shellJobDrainMs, 30 * 60 * 1000);
    });

    test('fromYaml parses shellJobDrainMs', () {
      expect(
        HeadlessConfig.fromYaml({'shellJobDrainMs': 60000}).shellJobDrainMs,
        60000,
      );
    });

    test('fromYaml accepts 0 (the drain kill switch)', () {
      expect(
        HeadlessConfig.fromYaml({'shellJobDrainMs': 0}).shellJobDrainMs,
        0,
      );
    });

    test('fromYaml rejects unknown keys, negatives, and non-integers', () {
      expect(() => HeadlessConfig.fromYaml({'bogus': 1}), throwsA(anything));
      expect(
        () => HeadlessConfig.fromYaml({'shellJobDrainMs': -1}),
        throwsA(anything),
      );
      expect(
        () => HeadlessConfig.fromYaml({'shellJobDrainMs': 'soon'}),
        throwsA(anything),
      );
      expect(() => HeadlessConfig.fromYaml('nope'), throwsA(anything));
    });

    test('toYaml round-trips through fromYaml', () {
      const config = HeadlessConfig(shellJobDrainMs: 5000);
      expect(config.toYaml(), contains('shellJobDrainMs: 5000'));
    });

    test('default liveness cadence is 5 minutes', () {
      const config = HeadlessConfig();
      expect(config.shellJobQuietMs, 5 * 60 * 1000);
      expect(defaultShellJobQuietMs, 5 * 60 * 1000);
    });

    test('fromYaml parses shellJobQuietMs', () {
      final config = HeadlessConfig.fromYaml({'shellJobQuietMs': 30000});
      expect(config.shellJobQuietMs, 30000);
      // Untouched knobs keep their defaults.
      expect(config.shellJobDrainMs, 30 * 60 * 1000);
    });

    test('fromYaml accepts 0 for shellJobQuietMs (liveness off)', () {
      expect(
        HeadlessConfig.fromYaml({'shellJobQuietMs': 0}).shellJobQuietMs,
        0,
      );
    });

    test('fromYaml rejects a bad shellJobQuietMs like the drain knob', () {
      expect(
        () => HeadlessConfig.fromYaml({'shellJobQuietMs': -1}),
        throwsA(anything),
      );
      expect(
        () => HeadlessConfig.fromYaml({'shellJobQuietMs': 'soon'}),
        throwsA(anything),
      );
    });

    test('compactOnExit defaults to true (gh-2507)', () {
      expect(const HeadlessConfig().compactOnExit, isTrue);
      expect(HeadlessConfig.fromYaml(null).compactOnExit, isTrue);
    });

    test('fromYaml parses compactOnExit: false (the kill switch)', () {
      final config = HeadlessConfig.fromYaml({'compactOnExit': false});
      expect(config.compactOnExit, isFalse);
      // Untouched knobs keep their defaults.
      expect(config.shellJobDrainMs, 30 * 60 * 1000);
    });

    test('fromYaml rejects a non-bool compactOnExit', () {
      expect(
        () => HeadlessConfig.fromYaml({'compactOnExit': 'no'}),
        throwsA(anything),
      );
      expect(
        () => HeadlessConfig.fromYaml({'compactOnExit': 1}),
        throwsA(anything),
      );
    });

    test('toYaml round-trips compactOnExit through fromYaml', () {
      const config = HeadlessConfig(compactOnExit: false);
      final yaml = config.toYaml();
      expect(yaml, contains('compactOnExit: false'));
      expect(
        HeadlessConfig.fromYaml(loadYaml(yaml)['headless']).compactOnExit,
        isFalse,
      );
    });

    test('fromYaml accepts compactOnExitAlways (review PRRT_…uPe: the '
        'registry-documented force switch + the YAML escape hatch back to '
        'gh-2507 folding for scripted bare `fa -p` runs)', () {
      // RED prediction: ConfigException
      // 'unknown "headless" key: compactOnExitAlways' today — the
      // parity registry (settings_registry.dart) documents the key,
      // but the parser's allow-list rejects it, so a user following
      // the registry hard-fails at boot.
      expect(
        HeadlessConfig.fromYaml({
          'compactOnExitAlways': true,
        }).compactOnExitAlways,
        isTrue,
      );
      expect(
        HeadlessConfig.fromYaml({
          'compactOnExitAlways': false,
        }).compactOnExitAlways,
        isFalse,
      );
      // Untouched knobs keep their defaults.
      expect(
        HeadlessConfig.fromYaml({'compactOnExitAlways': true}).compactOnExit,
        isTrue,
      );
      expect(
        () => HeadlessConfig.fromYaml({'compactOnExitAlways': 'yes'}),
        throwsA(anything),
      );
    });

    test('toYaml emits compactOnExitAlways only when non-default', () {
      expect(const HeadlessConfig().toYaml(), isNot(contains('Always')));
      const forced = HeadlessConfig(compactOnExitAlways: true);
      final yaml = forced.toYaml();
      expect(yaml, contains('compactOnExitAlways: true'));
      expect(
        HeadlessConfig.fromYaml(loadYaml(yaml)['headless']).compactOnExitAlways,
        isTrue,
      );
    });
  });

  group('compactOnExitFloorReached (the raw-history floor, gh-2507)', () {
    test('a trivial one-turn session stays under both floors', () {
      expect(
        compactOnExitFloorReached(messageCount: 3, estimatedTokens: 200),
        isFalse,
      );
    });

    test('the token floor alone fires (a few messages, one big result)', () {
      expect(
        compactOnExitFloorReached(
          messageCount: 4,
          estimatedTokens: compactOnExitMinTokens + 1,
        ),
        isTrue,
      );
    });

    test('the message floor alone fires (many tiny turns)', () {
      expect(
        compactOnExitFloorReached(
          messageCount: compactOnExitMinMessages + 1,
          estimatedTokens: 100,
        ),
        isTrue,
      );
    });

    test('AT a floor is NOT over it (strictly-greater gate)', () {
      expect(
        compactOnExitFloorReached(
          messageCount: compactOnExitMinMessages,
          estimatedTokens: compactOnExitMinTokens,
        ),
        isFalse,
      );
      expect(
        compactOnExitFloorReached(
          messageCount: 0,
          estimatedTokens: compactOnExitMinTokens,
        ),
        isFalse,
      );
      expect(
        compactOnExitFloorReached(
          messageCount: compactOnExitMinMessages,
          estimatedTokens: 0,
        ),
        isFalse,
      );
    });

    test(
      'the window-scaled token floor (gh-2892): max(flat, ratio × window)',
      () {
        const window = 700000;
        const ratio = 0.20;
        final ratioFloor = (window * ratio).round();
        expect(ratioFloor, 140000);
        // Under the scaled floor (but over the flat one) does NOT clear it.
        expect(
          compactOnExitFloorReached(
            messageCount: 4,
            estimatedTokens: 136000,
            tokenFloor: ratioFloor,
          ),
          isFalse,
        );
        // Over the scaled floor clears it.
        expect(
          compactOnExitFloorReached(
            messageCount: 4,
            estimatedTokens: 160000,
            tokenFloor: ratioFloor,
          ),
          isTrue,
        );
        // Ratio 0.0 → the flat floor again (legacy byte-identical).
        expect(
          compactOnExitFloorReached(
            messageCount: 4,
            estimatedTokens: compactOnExitMinTokens + 1,
            tokenFloor: compactOnExitMinTokens,
          ),
          isTrue,
        );
      },
    );

    test('the window-ratio gate is token-only: the message dimension is '
        'opt-in (gh-2892 review round 2)', () {
      // Token-only: 40 messages at 136k on a 140k floor do NOT clear.
      expect(
        compactOnExitFloorReached(
          messageCount: 40,
          estimatedTokens: 136000,
          tokenFloor: 140000,
          messageDimension: false,
        ),
        isFalse,
      );
      // …but over the floor still clears, message count aside.
      expect(
        compactOnExitFloorReached(
          messageCount: 40,
          estimatedTokens: 160000,
          tokenFloor: 140000,
          messageDimension: false,
        ),
        isTrue,
      );
      // Default keeps gh-2507: the message dimension is on.
      expect(
        compactOnExitFloorReached(
          messageCount: compactOnExitMinMessages + 1,
          estimatedTokens: 100,
        ),
        isTrue,
      );
    });
  });

  group('compactOnExitSkipReason (the exit-pass gate, gh-2507)', () {
    String? skip({
      bool hasSession = true,
      bool compactOnExit = true,
      bool compactionEnabled = true,
      bool abortRequested = false,
      int messageCount = 4,
      int estimatedTokens = compactOnExitMinTokens + 1,
    }) => compactOnExitSkipReason(
      hasSession: hasSession,
      compactOnExit: compactOnExit,
      compactionEnabled: compactionEnabled,
      abortRequested: abortRequested,
      messageCount: messageCount,
      estimatedTokens: estimatedTokens,
    );

    test('a clean above-floor session runs the pass', () {
      expect(skip(), isNull);
    });

    test('no session, kill switch, disabled engine, abort → skip', () {
      expect(skip(hasSession: false), isNotNull);
      expect(skip(compactOnExit: false), isNotNull);
      expect(skip(compactionEnabled: false), isNotNull);
      expect(skip(abortRequested: true), isNotNull);
    });

    test('an empty transcript and a below-floor session → skip', () {
      expect(skip(messageCount: 0), isNotNull);
      expect(skip(messageCount: 2, estimatedTokens: 100), isNotNull);
    });

    test('the reasons are distinct and diagnostic (the A/B fa.log reads)', () {
      expect(skip(hasSession: false), 'no session');
      expect(skip(compactOnExit: false), contains('compactOnExit'));
      expect(skip(compactionEnabled: false), contains('disabled'));
      expect(skip(abortRequested: true), contains('abort'));
      expect(skip(messageCount: 0), contains('empty'));
      expect(skip(messageCount: 2, estimatedTokens: 100), contains('floor'));
    });
  });

  /// gh-2892 UT-2/UT-3: the pure truth-table for the extended gate —
  /// session-reuse intent, the window-ratio floor and the learned
  /// message-cap bypass, across the ticket's window × token × ratio
  /// matrix. Defaults keep the legacy gh-2507 behavior (named session,
  /// no window → flat floor).
  group('compactOnExitSkipReason: session intent + window floor (gh-2892)', () {
    String? skip({
      bool hasSession = true,
      bool compactOnExit = true,
      bool compactionEnabled = true,
      bool abortRequested = false,
      int messageCount = 4,
      required int estimatedTokens,
      bool explicitSessionTarget = true,
      bool compactOnExitAlways = false,
      int? contextWindowTokens,
      double minWindowRatio = defaultCompactOnExitMinWindowRatio,
      int? learnedMessageCap,
      int learnedMessageCapMargin = kMessageCapDefaultMargin,
    }) => compactOnExitSkipReason(
      hasSession: hasSession,
      compactOnExit: compactOnExit,
      compactionEnabled: compactionEnabled,
      abortRequested: abortRequested,
      messageCount: messageCount,
      estimatedTokens: estimatedTokens,
      explicitSessionTarget: explicitSessionTarget,
      compactOnExitAlways: compactOnExitAlways,
      contextWindowTokens: contextWindowTokens,
      minWindowRatio: minWindowRatio,
      learnedMessageCap: learnedMessageCap,
      learnedMessageCapMargin: learnedMessageCapMargin,
    );

    test('an unnamed one-shot print run skips (session-reuse intent)', () {
      expect(
        skip(explicitSessionTarget: false, estimatedTokens: 250000),
        'ephemeral print run (no --session/--resume)',
      );
    });

    test('an explicit --compact-on-exit forces always on an unnamed run', () {
      expect(
        skip(
          explicitSessionTarget: false,
          compactOnExitAlways: true,
          estimatedTokens: 250000,
        ),
        isNull,
      );
    });

    test('the ephemeral gate sits AFTER the kill switch', () {
      final reason = skip(
        explicitSessionTarget: false,
        compactOnExit: false,
        estimatedTokens: 250000,
      );
      expect(reason, contains('kill switch'));
      expect(reason, isNot(contains('ephemeral')));
    });

    test('the ephemeral gate sits BEFORE engine-disabled and abort', () {
      final disabled = skip(
        explicitSessionTarget: false,
        compactionEnabled: false,
        estimatedTokens: 250000,
      );
      expect(disabled, contains('ephemeral'));
      final aborted = skip(
        explicitSessionTarget: false,
        abortRequested: true,
        estimatedTokens: 250000,
      );
      expect(aborted, contains('ephemeral'));
    });

    test(
      'window truth-table: (200k, 700k, 1M) × (3k..250k) × ratio (0.0, 0.20)',
      () {
        // Ratio 0.20: the floor is max(4096, round(window * 0.20)).
        // 200k → 40k: only 3k is under it.
        expect(
          skip(contextWindowTokens: 200000, estimatedTokens: 3000),
          contains('below window ratio floor'),
        );
        expect(
          skip(contextWindowTokens: 200000, estimatedTokens: 50000),
          isNull,
        );
        expect(
          skip(contextWindowTokens: 200000, estimatedTokens: 136000),
          isNull,
        );
        // 700k → 140k: the live pr_review stall shape (136k = 19.4%).
        expect(
          skip(contextWindowTokens: 700000, estimatedTokens: 50000),
          'below window ratio floor (7% < 20%)',
        );
        expect(
          skip(contextWindowTokens: 700000, estimatedTokens: 136000),
          'below window ratio floor (19% < 20%)',
        );
        // AT the exact ratio floor is NOT over it (strictly-greater, the
        // legacy gate semantic — a session AT a floor is under it).
        expect(
          skip(contextWindowTokens: 700000, estimatedTokens: 140000),
          'below window ratio floor (20% < 20%)',
        );
        expect(
          skip(contextWindowTokens: 700000, estimatedTokens: 139999),
          contains('below window ratio floor'),
        );
        expect(
          skip(contextWindowTokens: 700000, estimatedTokens: 140001),
          isNull,
        );
        expect(
          skip(contextWindowTokens: 700000, estimatedTokens: 150000),
          isNull,
        );
        expect(
          skip(contextWindowTokens: 700000, estimatedTokens: 250000),
          isNull,
        );
        // 1M → 200k: everything under it skips.
        expect(
          skip(contextWindowTokens: 1000000, estimatedTokens: 136000),
          'below window ratio floor (14% < 20%)',
        );
        expect(
          skip(contextWindowTokens: 1000000, estimatedTokens: 150000),
          contains('below window ratio floor'),
        );
        expect(
          skip(contextWindowTokens: 1000000, estimatedTokens: 250000),
          isNull,
        );

        // Ratio 0.0 restores the legacy flat 4096 floor byte-identically.
        expect(
          skip(
            contextWindowTokens: 700000,
            minWindowRatio: 0.0,
            estimatedTokens: 3000,
          ),
          'below the floor',
        );
        expect(
          skip(
            contextWindowTokens: 700000,
            minWindowRatio: 0.0,
            estimatedTokens: 50000,
          ),
          isNull,
        );
        // The message dimension survives ratio 0.0 unchanged.
        expect(
          skip(
            contextWindowTokens: 700000,
            minWindowRatio: 0.0,
            messageCount: compactOnExitMinMessages + 1,
            estimatedTokens: 100,
          ),
          isNull,
        );
      },
    );

    test('unknown/zero window falls back to the flat floor (E4)', () {
      expect(
        skip(contextWindowTokens: 0, estimatedTokens: 3000),
        'below the floor',
      );
      expect(
        skip(contextWindowTokens: -1, estimatedTokens: 3000),
        'below the floor',
      );
      expect(
        skip(contextWindowTokens: null, estimatedTokens: 3000),
        'below the floor',
      );
      expect(skip(contextWindowTokens: 0, estimatedTokens: 50000), isNull);
    });

    test('gh-1680 learned message-cap proximity bypasses the ratio floor '
        '(AC3: fires at 100k/700k with cap 50 and 45 msgs)', () {
      // 136k/700k = 19.4% < 20% → the ratio floor alone would skip.
      expect(
        skip(contextWindowTokens: 700000, estimatedTokens: 136000),
        contains('below window ratio floor'),
      );
      // Near the learned cap the pass runs even below the ratio floor.
      expect(
        skip(
          contextWindowTokens: 700000,
          estimatedTokens: 136000,
          learnedMessageCap: 50,
          messageCount: 45,
        ),
        isNull,
      );
      // At the cap itself (margin 0) still fires; well below it — with
      // the ratio floor now token-only — skips (the legacy > 16
      // message dimension no longer rescues it; gh-2892 review round 2).
      expect(
        skip(
          contextWindowTokens: 700000,
          estimatedTokens: 136000,
          learnedMessageCap: 50,
          messageCount: 50,
          learnedMessageCapMargin: 0,
        ),
        isNull,
      );
      expect(
        skip(
          contextWindowTokens: 700000,
          estimatedTokens: 136000,
          learnedMessageCap: 50,
          messageCount: 45,
          learnedMessageCapMargin: 0,
        ),
        contains('below window ratio floor'),
      );
      expect(
        skip(
          contextWindowTokens: 700000,
          estimatedTokens: 500,
          learnedMessageCap: 50,
          messageCount: 12,
        ),
        contains('below window ratio floor'),
      );
      // A cap at/below the margin stands down (gh-1680 PR #1695 rule)
      // — and the legacy message dimension (> 16 msgs) is untouched:
      // with only 12 messages and 500 tokens the ratio floor skips.
      expect(
        skip(
          contextWindowTokens: 700000,
          estimatedTokens: 500,
          learnedMessageCap: 10,
          messageCount: 12,
        ),
        contains('below window ratio floor'),
      );
    });

    test('the ratio floor is token-only: many messages do not clear it '
        '(review PRRT_…uNM: a named leg at 136k/700k with 40 foldable '
        'messages must skip)', () {
      // RED prediction: compactOnExitSkipReason returns null today —
      // the legacy gh-2507 message dimension (messageCount > 16)
      // clears the floor inside compactOnExitFloorReached regardless
      // of window fill, so the flagship AC2 shape (a named review leg
      // at 136k/700k = 19.4% with 20–30 sequential tool calls) still
      // pays the exit-pass stall the ticket exists to kill.
      expect(
        skip(
          messageCount: 40,
          estimatedTokens: 136000,
          contextWindowTokens: 700000,
        ),
        contains('below window ratio floor'),
      );
      // A tiny fill with many messages skips the same way: the
      // window-ratio gate never sees the message dimension.
      expect(
        skip(
          messageCount: 40,
          estimatedTokens: 900,
          contextWindowTokens: 700000,
        ),
        contains('below window ratio floor'),
      );
    });

    test('the legacy message dimension survives only where no ratio scaling '
        'is in play (the ratio-0.0 restore and the unknown window)', () {
      // ratio 0.0 → gh-2507 byte-identical: > 16 messages folds even
      // far below the flat token floor.
      expect(
        skip(
          messageCount: 40,
          estimatedTokens: 500,
          contextWindowTokens: 700000,
          minWindowRatio: 0.0,
        ),
        isNull,
      );
      // No known window → the flat floor + the legacy message
      // dimension (no ratio knowledge to gate on).
      expect(skip(messageCount: 40, estimatedTokens: 500), isNull);
    });

    test('the cap bypass never overrides the kill switch or an abort', () {
      expect(
        skip(
          contextWindowTokens: 700000,
          estimatedTokens: 136000,
          learnedMessageCap: 50,
          messageCount: 45,
          compactOnExit: false,
        ),
        contains('kill switch'),
      );
      expect(
        skip(
          contextWindowTokens: 700000,
          estimatedTokens: 136000,
          learnedMessageCap: 50,
          messageCount: 45,
          abortRequested: true,
        ),
        contains('abort'),
      );
    });
  });

  group('HeadlessConfig exit-knobs (gh-2892)', () {
    test('defaults: ratio 0.20, exit timeout 45s', () {
      const config = HeadlessConfig();
      expect(config.compactOnExitMinWindowRatio, 0.20);
      expect(config.compactOnExitTimeoutSeconds, 45);
      expect(defaultCompactOnExitMinWindowRatio, 0.20);
      expect(defaultCompactOnExitTimeoutSeconds, 45);
    });

    test(
      'fromYaml parses the ratio (int and double forms) and the timeout',
      () {
        expect(
          HeadlessConfig.fromYaml({
            'compactOnExitMinWindowRatio': 0.25,
          }).compactOnExitMinWindowRatio,
          0.25,
        );
        // YAML `0` parses as an int — the legacy-restore value.
        expect(
          HeadlessConfig.fromYaml({
            'compactOnExitMinWindowRatio': 0,
          }).compactOnExitMinWindowRatio,
          0.0,
        );
        expect(
          HeadlessConfig.fromYaml({
            'compactOnExitTimeoutSeconds': 90,
          }).compactOnExitTimeoutSeconds,
          90,
        );
      },
    );

    test('fromYaml rejects ratios outside [0.0, 1.0] and non-numbers', () {
      expect(
        () => HeadlessConfig.fromYaml({'compactOnExitMinWindowRatio': -0.1}),
        throwsA(anything),
      );
      expect(
        () => HeadlessConfig.fromYaml({'compactOnExitMinWindowRatio': 1.5}),
        throwsA(anything),
      );
      expect(
        () => HeadlessConfig.fromYaml({'compactOnExitMinWindowRatio': 'low'}),
        throwsA(anything),
      );
    });

    test('fromYaml rejects negative and zero timeouts (AC5)', () {
      expect(
        () => HeadlessConfig.fromYaml({'compactOnExitTimeoutSeconds': -1}),
        throwsA(anything),
      );
      expect(
        () => HeadlessConfig.fromYaml({'compactOnExitTimeoutSeconds': 0}),
        throwsA(anything),
      );
      expect(
        () => HeadlessConfig.fromYaml({'compactOnExitTimeoutSeconds': 1.5}),
        throwsA(anything),
      );
    });

    test('toYaml round-trips the new knobs through fromYaml', () {
      const config = HeadlessConfig(
        compactOnExitMinWindowRatio: 0.3,
        compactOnExitTimeoutSeconds: 60,
      );
      final yaml = config.toYaml();
      expect(yaml, contains('compactOnExitMinWindowRatio: 0.3'));
      expect(yaml, contains('compactOnExitTimeoutSeconds: 60'));
      final parsed = HeadlessConfig.fromYaml(loadYaml(yaml)['headless']);
      expect(parsed.compactOnExitMinWindowRatio, 0.3);
      expect(parsed.compactOnExitTimeoutSeconds, 60);
    });

    test('toYaml omits at-default knobs (the legacy shape stays stable)', () {
      const config = HeadlessConfig();
      final yaml = config.toYaml();
      expect(yaml, isNot(contains('compactOnExitMinWindowRatio')));
      expect(yaml, isNot(contains('compactOnExitTimeoutSeconds')));
    });

    test('fromYaml rejects unknown keys next to the new knobs', () {
      expect(
        () => HeadlessConfig.fromYaml({'compactOnExitMinWindow': 0.2}),
        throwsA(anything),
      );
    });
  });

  group('compactOnExit precedence (gh-2892 AC1)', () {
    test('CLI flag > FA_COMPACT_ON_EXIT > config > default true', () {
      // Default.
      expect(resolveCompactOnExit(config: true), isTrue);
      expect(resolveCompactOnExit(config: true, flag: null, env: null), isTrue);
      // Config loses to env, env loses to flag.
      expect(
        resolveCompactOnExit(config: true, env: false),
        isFalse,
        reason: 'FA_COMPACT_ON_EXIT=0 beats headless.compactOnExit: true',
      );
      expect(
        resolveCompactOnExit(config: false, env: true),
        isTrue,
        reason: 'FA_COMPACT_ON_EXIT=1 beats headless.compactOnExit: false',
      );
      expect(
        resolveCompactOnExit(config: false, env: false, flag: true),
        isTrue,
        reason: '--compact-on-exit beats FA_COMPACT_ON_EXIT=0',
      );
      expect(
        resolveCompactOnExit(config: true, env: true, flag: false),
        isFalse,
        reason: '--no-compact-on-exit beats everything',
      );
    });

    test('FA_COMPACT_ON_EXIT parses the on/off/off-word spellings', () {
      expect(compactOnExitFromEnv(const {}), isNull);
      expect(compactOnExitFromEnv(const {'FA_COMPACT_ON_EXIT': ''}), isNull);
      expect(compactOnExitFromEnv(const {'FA_COMPACT_ON_EXIT': '1'}), isTrue);
      expect(
        compactOnExitFromEnv(const {'FA_COMPACT_ON_EXIT': 'true'}),
        isTrue,
      );
      expect(compactOnExitFromEnv(const {'FA_COMPACT_ON_EXIT': 'on'}), isTrue);
      expect(compactOnExitFromEnv(const {'FA_COMPACT_ON_EXIT': '0'}), isFalse);
      expect(
        compactOnExitFromEnv(const {'FA_COMPACT_ON_EXIT': 'false'}),
        isFalse,
      );
      expect(
        compactOnExitFromEnv(const {'FA_COMPACT_ON_EXIT': 'off'}),
        isFalse,
      );
    });

    test('malformed FA_COMPACT_ON_EXIT fails fast naming the var (E1)', () {
      expect(
        () => compactOnExitFromEnv(const {'FA_COMPACT_ON_EXIT': 'maybe'}),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('FA_COMPACT_ON_EXIT'),
          ),
        ),
      );
    });

    test(
      'withCompactOnExitPrecedence merges flag/env ahead of the YAML bool',
      () {
        const base = HeadlessConfig(compactOnExit: true);
        final envOff = base.withCompactOnExitPrecedence(
          env: const {'FA_COMPACT_ON_EXIT': '0'},
        );
        expect(envOff.compactOnExit, isFalse);
        expect(envOff.compactOnExitAlways, isFalse);
        expect(
          envOff.compactOnExitMinWindowRatio,
          base.compactOnExitMinWindowRatio,
        );

        final flagOff = envOff.withCompactOnExitPrecedence(flag: false);
        expect(flagOff.compactOnExit, isFalse);

        final forced = base.withCompactOnExitPrecedence(
          flag: true,
          env: const {'FA_COMPACT_ON_EXIT': '0'},
        );
        expect(forced.compactOnExit, isTrue);
        expect(forced.compactOnExitAlways, isTrue);

        final envOn = base.withCompactOnExitPrecedence(
          env: const {'FA_COMPACT_ON_EXIT': '1'},
        );
        expect(envOn.compactOnExit, isTrue);
        expect(envOn.compactOnExitAlways, isTrue);

        // Config-only true stays named-only (no explicit force).
        expect(base.compactOnExitAlways, isFalse);
        // Untouched values keep the identity (no copy churn).
        expect(base.withCompactOnExitPrecedence(env: const {}), same(base));
      },
    );
  });

  group('headlessJobDrainAction (the pure drain decision, gh-1459)', () {
    final now = DateTime.utc(2026, 10, 9, 13, 42);
    final deadline = now.add(const Duration(minutes: 30));
    HeadlessDrainAction decide({
      bool sub = false,
      bool shell = false,
      DateTime? at,
      bool disabled = false,
    }) => headlessJobDrainAction(
      hasActiveSubAgents: sub,
      hasActiveShellJobs: shell,
      now: at ?? now,
      deadline: deadline,
      shellDrainDisabled: disabled,
    );
    test('active jobs with ceiling budget → drain', () {
      expect(decide(sub: true), HeadlessDrainAction.drain);
      expect(decide(shell: true), HeadlessDrainAction.drain);
      expect(decide(sub: true, shell: true), HeadlessDrainAction.drain);
    });
    test('no active jobs → exit (regardless of the ceiling)', () {
      expect(decide(), HeadlessDrainAction.exit);
      expect(
        decide(at: deadline.add(const Duration(hours: 1))),
        HeadlessDrainAction.exit,
      );
    });
    test('ceiling exceeded with active jobs → detach (the shared ceiling)', () {
      expect(
        decide(sub: true, shell: true, at: deadline),
        HeadlessDrainAction.detach,
      );
      expect(
        decide(shell: true, at: deadline.add(const Duration(seconds: 1))),
        HeadlessDrainAction.detach,
      );
      // Subagents too — under a non-zero ceiling BOTH legs share it.
      expect(
        decide(sub: true, at: deadline.add(const Duration(seconds: 1))),
        HeadlessDrainAction.detach,
      );
    });
    test(
      'shellDrainDisabled (shellJobDrainMs: 0) with ONLY subagents → drain — '
      'the kill switch is shell-job-scoped; the pre-gh-1459 subagent '
      'drain stays unconditional',
      () {
        expect(decide(sub: true, disabled: true), HeadlessDrainAction.drain);
        // Even with the ceiling spent: subagent-only waits ignore it.
        expect(
          decide(
            sub: true,
            at: deadline.add(const Duration(hours: 1)),
            disabled: true,
          ),
          HeadlessDrainAction.drain,
        );
      },
    );
    test('shellDrainDisabled with shell jobs → detach immediately (even with '
        'ceiling budget)', () {
      expect(decide(shell: true, disabled: true), HeadlessDrainAction.detach);
      expect(
        decide(sub: true, shell: true, disabled: true),
        HeadlessDrainAction.detach,
      );
      expect(decide(disabled: true), HeadlessDrainAction.exit);
    });
  });

  group('headlessDrainDetachCause (the detach-line attribution, gh-1459)', () {
    test('the ceiling spent names the ceiling', () {
      expect(
        headlessDrainDetachCause(drainMs: 1800000, reactionCapEnded: false),
        'drain ceiling (1800000 ms)',
      );
    });
    test('the defensive reaction cap ending the drain names the cap, not the '
        'ceiling (gh-2869: raw timer wakes are never "rounds")', () {
      expect(
        headlessDrainDetachCause(drainMs: 1800000, reactionCapEnded: true),
        'reaction cap (64 reactions)',
      );
    });
  });

  group('headlessDrainSleepBoundary (the gh-2869 I2 forward-sleep target)', () {
    final now = DateTime.utc(2026, 10, 9, 13, 42);
    final deadline = now.add(const Duration(minutes: 30));
    DateTime boundary({
      required Duration wake,
      required bool steerDue,
      DateTime? at,
    }) => headlessDrainSleepBoundary(
      now: at ?? now,
      wake: wake,
      steerDue: steerDue,
      deadline: deadline,
    );
    test('a positive wake targets the next quiet crossing (now + wake)', () {
      expect(
        boundary(wake: const Duration(milliseconds: 40), steerDue: false),
        now.add(const Duration(milliseconds: 40)),
      );
    });
    test('the ceiling wake targets the deadline itself', () {
      expect(
        boundary(wake: deadline.difference(now), steerDue: false),
        deadline,
      );
    });
    test('the clamped instant wake (nothing due) targets the deadline — '
        'the run-38120494810 zero-spin clamp', () {
      expect(boundary(wake: Duration.zero, steerDue: false), deadline);
      expect(
        boundary(wake: const Duration(milliseconds: -1), steerDue: false),
        deadline,
      );
    });
    test('a due instant steer wake targets now — already reached, the '
        'crossing is consumed right after the round', () {
      final zero = boundary(wake: Duration.zero, steerDue: true);
      expect(headlessDrainBoundaryReached(after: now, boundary: zero), isTrue);
      final late = boundary(
        wake: const Duration(milliseconds: -2),
        steerDue: true,
      );
      expect(headlessDrainBoundaryReached(after: now, boundary: late), isTrue);
    });
  });

  group('headlessDrainBoundaryReached (the gh-2869 I2 coherent arrival)', () {
    final now = DateTime.utc(2026, 10, 9, 13, 42);
    final boundary = now.add(const Duration(minutes: 5));
    bool reached(DateTime after) =>
        headlessDrainBoundaryReached(after: after, boundary: boundary);
    test('the tolerance covers the real OS timer slack (AC1: 1..25 ms)', () {
      expect(headlessDrainEarlyWakeToleranceMs, 25);
    });
    test('an early wake within the tolerance counts the boundary as '
        'reached — the gh-2863 jitter never spins an unconsumed round', () {
      expect(
        reached(boundary.subtract(const Duration(milliseconds: 5))),
        isTrue,
      );
      expect(
        reached(boundary.subtract(const Duration(milliseconds: 1))),
        isTrue,
      );
      expect(reached(boundary), isTrue);
      expect(reached(boundary.add(const Duration(milliseconds: 1))), isTrue);
      expect(
        reached(boundary.subtract(const Duration(milliseconds: 25))),
        isTrue,
        reason: 'the tolerance edge is inclusive',
      );
    });
    test('a wake beyond the tolerance is NOT reached, and the re-sleep '
        'remainder is strictly positive — no zero-duration unconsumed '
        'spin state exists', () {
      final after = boundary.subtract(const Duration(milliseconds: 26));
      expect(reached(after), isFalse);
      final remainder = boundary.difference(after);
      expect(remainder > Duration.zero, isTrue);
    });
  });

  group('headlessDrainReactionCap (the gh-2869 I3 defensive bound)', () {
    test('a dedicated high reaction-turn safety cap ≥ 64', () {
      expect(headlessDrainReactionCap, greaterThanOrEqualTo(64));
    });
    test('scales above ceil(drainMs / quietMs) + maxJobs for the default '
        'and the 1-minute cadence shapes', () {
      const maxJobs = 8;
      expect(
        headlessDrainReactionCap,
        greaterThan((30 * 60 * 1000) ~/ (5 * 60 * 1000) + maxJobs),
      );
      expect(
        headlessDrainReactionCap,
        greaterThan((30 * 60 * 1000) ~/ (60 * 1000) + maxJobs),
      );
    });
  });

  group('headlessDrainRoundSleep (the round ceiling sleep, gh-1459)', () {
    test('a positive wake sleeps its bound', () {
      expect(
        headlessDrainRoundSleep(
          wake: const Duration(milliseconds: 40),
          steerDue: false,
          remainingCeiling: const Duration(milliseconds: 60),
        ),
        const Duration(milliseconds: 40),
      );
    });
    test('a due steer keeps the instant wake — the crossing fires right '
        'after the round, on cadence', () {
      expect(
        headlessDrainRoundSleep(
          wake: Duration.zero,
          steerDue: true,
          remainingCeiling: const Duration(milliseconds: 60),
        ),
        Duration.zero,
      );
    });
    test('a non-positive wake with nothing to consume sleeps the remaining '
        'ceiling — never a spin that beats the wall budget to the round cap '
        '(run 38120494810)', () {
      expect(
        headlessDrainRoundSleep(
          wake: Duration.zero,
          steerDue: false,
          remainingCeiling: const Duration(milliseconds: 60),
        ),
        const Duration(milliseconds: 60),
      );
      expect(
        headlessDrainRoundSleep(
          wake: const Duration(milliseconds: -1),
          steerDue: false,
          remainingCeiling: const Duration(seconds: 3),
        ),
        const Duration(seconds: 3),
      );
    });
  });

  group(
    'headlessJobLivenessAction (the pure liveness decision, gh-1459 ask #4)',
    () {
      const quietMs = 5 * 60 * 1000;
      test('a crossed quiet threshold with no probe → steer', () {
        expect(
          headlessJobLivenessAction(
            elapsedMs: 5 * 60 * 1000,
            quietMs: quietMs,
            lastConsumedBucket: 0,
            probedSinceLastConsumption: false,
          ),
          HeadlessLivenessAction.steer,
        );
        expect(
          headlessJobLivenessAction(
            elapsedMs: 10 * 60 * 1000 + 1,
            quietMs: quietMs,
            lastConsumedBucket: 1,
            probedSinceLastConsumption: false,
          ),
          HeadlessLivenessAction.steer,
        );
      });
      test('below the first threshold, or a consumed one → wait', () {
        expect(
          headlessJobLivenessAction(
            elapsedMs: quietMs - 1,
            quietMs: quietMs,
            lastConsumedBucket: 0,
            probedSinceLastConsumption: false,
          ),
          HeadlessLivenessAction.wait,
        );
        expect(
          headlessJobLivenessAction(
            elapsedMs: 10 * 60 * 1000,
            quietMs: quietMs,
            lastConsumedBucket: 2,
            probedSinceLastConsumption: false,
          ),
          HeadlessLivenessAction.wait,
        );
      });
      test('a probe since the last consumption → skip (the crossing is '
          'consumed, never re-steered)', () {
        expect(
          headlessJobLivenessAction(
            elapsedMs: 10 * 60 * 1000,
            quietMs: quietMs,
            lastConsumedBucket: 1,
            probedSinceLastConsumption: true,
          ),
          HeadlessLivenessAction.skip,
        );
      });
      test('quietMs 0 disables liveness entirely', () {
        expect(
          headlessJobLivenessAction(
            elapsedMs: 60 * 60 * 1000,
            quietMs: 0,
            lastConsumedBucket: 0,
            probedSinceLastConsumption: false,
          ),
          HeadlessLivenessAction.wait,
        );
      });
    },
  );

  group('headlessLivenessElapsedText (the notice elapsed clause)', () {
    test('minutes at and past the first minute, seconds below', () {
      expect(headlessLivenessElapsedText(const Duration(minutes: 12)), '12m');
      expect(headlessLivenessElapsedText(const Duration(minutes: 5)), '5m');
      expect(headlessLivenessElapsedText(const Duration(seconds: 45)), '45s');
    });
    test('a negative elapsed (fake-clock seam) clamps to 0s, never "-3s"', () {
      // ShellJobEntry.startedAt is real DateTime.now() while the drain ITs
      // run on a fake waiting clock — the text must survive the clock
      // sitting behind startedAt.
      expect(
        headlessLivenessElapsedText(const Duration(milliseconds: -3)),
        '0s',
      );
      expect(headlessLivenessElapsedText(const Duration(seconds: -90)), '0s');
    });
  });

  group('headlessDrainActiveNoticeText (the drain-entry notice, gh-2494)', () {
    test('single job: contract, quiet-on clause, ceiling clause, id', () {
      final text = headlessDrainActiveNoticeText(
        jobIds: const ['sh-1-abc'],
        quietMs: 5 * 60 * 1000,
        drainMs: 30 * 60 * 1000,
      );
      expect(text, startsWith('<system-notice>'));
      expect(text, endsWith('</system-notice>'));
      expect(text, contains('drain active'));
      expect(text, contains('sh-1-abc'));
      expect(text, contains('1 job(s)'));
      // The end-turn contract and the settle wake.
      expect(text, contains('your turn'));
      expect(text, contains('settle'));
      expect(text, contains('do not sleep or poll'));
      // Configuration facts, honestly branched.
      expect(text, contains('every 5m'));
      expect(text, contains('30m'));
    });

    test(
      'quiet disabled: the off clause names the knob, no cadence promise',
      () {
        final text = headlessDrainActiveNoticeText(
          jobIds: const ['sh-1-abc'],
          quietMs: 0,
          drainMs: 30 * 60 * 1000,
        );
        expect(text, contains('headless.shellJobQuietMs: 0'));
        expect(text, isNot(contains('every ')));
      },
    );

    test('many jobs: bounded id list with the overflow clause (E2)', () {
      final text = headlessDrainActiveNoticeText(
        jobIds: const [
          'sh-1-a',
          'sh-2-b',
          'sh-3-c',
          'sh-4-d',
          'sh-5-e',
          'sh-6-f',
          'sh-7-g',
        ],
        quietMs: 0,
        drainMs: 30 * 60 * 1000,
      );
      expect(text, contains('7 job(s)'));
      expect(text, contains('sh-5-e'));
      expect(text, isNot(contains('sh-6-f')));
      expect(text, contains('+2 more'));
    });

    test('carries only ids/counts/config facts — no command or log content '
        '(IT-3 shape)', () {
      // The builder signature takes ids and configuration primitives
      // ONLY: there is no parameter a command body, log tail, or any
      // job-log content could ride in on.
      final text = headlessDrainActiveNoticeText(
        jobIds: const ['sh-1-abc'],
        quietMs: 0,
        drainMs: 30 * 60 * 1000,
      );
      expect(text, isNot(contains('FA_TOKEN')));
      expect(text, isNot(contains('echo')));
      expect(text, isNot(contains('tail:')));
      expect(text, isNot(contains('Log:')));
    });
  });

  group('headless drain deadline refresh (gh-3227 AC4)', () {
    final t0 = DateTime(2027, 1, 2, 12, 0, 0);
    DateTime at(int ms) => t0.add(Duration(milliseconds: ms));

    test('headlessDrainRefreshedDeadline extends a spent deadline to a full '
        'window from now', () {
      final deadline = at(0).add(const Duration(milliseconds: 400));
      // Reaction turn ended at 610 of a 400ms ceiling: the new stage gets
      // 400ms from NOW, not the -210ms leftover.
      expect(
        headlessDrainRefreshedDeadline(
          deadline: deadline,
          now: at(610),
          drainMs: 400,
        ),
        at(1010),
      );
    });

    test(
      'headlessDrainRefreshedDeadline never SHORTENS a longer deadline',
      () {
        // The old deadline still had 700ms of budget; now+drainMs (500)
        // is below it — the max() keeps the longer boundary.
        final deadline = at(0).add(const Duration(milliseconds: 800));
        expect(
          headlessDrainRefreshedDeadline(
            deadline: deadline,
            now: at(100),
            drainMs: 400,
          ),
          deadline,
        );
      },
    );

    test('headlessDrainRefreshedDeadline with drainMs 0 is a no-op while '
        'the deadline is still future', () {
      final deadline = at(0).add(const Duration(milliseconds: 400));
      expect(
        headlessDrainRefreshedDeadline(
          deadline: deadline,
          now: at(100),
          drainMs: 0,
        ),
        deadline,
      );
    });

    test('headlessDrainSpawnedNewWork: a shell job newer than the '
        'high-water mark is a spawn', () {
      expect(
        headlessDrainSpawnedNewWork(
          shellStartedHighWater: at(100),
          shellStartedAts: [at(100), at(250)],
          knownSubagentIds: const {'a'},
          subagentIds: const ['a'],
        ),
        isTrue,
      );
    });

    test('headlessDrainSpawnedNewWork: no new shell starts and no new '
        'subagent ids is NOT a spawn (passive wake)', () {
      expect(
        headlessDrainSpawnedNewWork(
          shellStartedHighWater: at(100),
          shellStartedAts: [at(100)],
          knownSubagentIds: const {'a', 'b'},
          subagentIds: const {'b', 'a'},
        ),
        isFalse,
      );
    });

    test('headlessDrainSpawnedNewWork: a subagent id outside the known set '
        'is a spawn (TaskJob carries no timestamp)', () {
      expect(
        headlessDrainSpawnedNewWork(
          shellStartedHighWater: at(100),
          shellStartedAts: const [],
          knownSubagentIds: const {'a'},
          subagentIds: const ['a', 'child-2'],
        ),
        isTrue,
      );
    });

    test('headlessDrainSpawnedNewWork: empty tracking state (no jobs at '
        'drain entry) detects the first spawn', () {
      expect(
        headlessDrainSpawnedNewWork(
          shellStartedHighWater: null,
          shellStartedAts: [at(50)],
          knownSubagentIds: const {},
          subagentIds: const {},
        ),
        isTrue,
      );
      expect(
        headlessDrainSpawnedNewWork(
          shellStartedHighWater: null,
          shellStartedAts: const [],
          knownSubagentIds: const {},
          subagentIds: const {},
        ),
        isFalse,
      );
    });
  });
}
