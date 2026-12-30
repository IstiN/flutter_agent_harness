/// Unit tests for the headless run-lifecycle config and drain policy
/// (gh-1459): the `headless:` yaml section, the pure drain decision
/// (active jobs → drain; none → exit; ceiling exceeded → detach), and the
/// pure liveness-steer decision (ask #4: one notice per quiet-threshold
/// crossing, skipped when the model probed the job since the last one).
library;

import 'package:flutter_agent_harness/src/cli/headless_config.dart';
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
}
