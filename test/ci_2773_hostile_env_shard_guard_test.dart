// Copyright (c) 2026, the Flutter Agent Harness authors. Use of this source
// code is governed by a MIT license that can be found in the LICENSE file.

/// gh-2773 — `hostile-env` runs SHARDED, not on a growing fixed timeout.
///
/// The leg re-ran the entire non-integration suite (`dart test
/// --exclude-tags integration`, 17,358 tests as of PR #2770) in ONE
/// unsharded `ubuntu-latest` job, so its wall time grew monotonically
/// with the suite and its `timeout-minutes` had to be raised again every
/// few months (gh-2769's emergency 15 → 25 after tag run 49451824971
/// killed the leg at 15m11s mid-suite — a wall-time/allocation failure,
/// `main` green on the same commit). This card fixes the structure, not
/// the number: `hostile-shards` (matrix 0..3, `ubuntu-24.04-arm`, the
/// poisoned ambient env verbatim) runs the suite through the proven
/// test-core manifest machinery (scripts/shard_files.py +
/// scripts/assert_shard_manifest.py), and `hostile-env` becomes the
/// fan-in that keeps the ONE required check context `Hostile ambient
/// env` and fails the leg loudly when any shard is not green.
///
/// Deliberately YAML-level asserts (the ci_2769 /
/// ci_core_shard_timeout_guard static pattern):
///  AC1  the shard matrix shape: id `hostile-shards`, 4 shards
///       [0,1,2,3], `fail-fast: false` (a timed-out shard must not
///       cancel its siblings — E2), `ubuntu-24.04-arm` (runner-class
///       parity with test-core, the ticket's Q1 default), and NO
///       job-level scope `if` — a path-filtered matrix skip posts the
///       LITERAL unrendered `shard ${{ matrix.shard }}` check name (the
///       ci.yml test-core warning); the scope fastpass is step-level.
///  AC2  env-poisoning parity: the shard job exports the identical
///       poisoned ambient env block verbatim (the env IS the leg —
///       #675/gh-1198), and any provider-related `FA_*`/`FAH_*` key that
///       exists on the fan-in must also exist on the shard job with the
///       same value (the propagation direction the ticket names).
///  AC3  timeout doctrine: per-shard `timeout-minutes` declared and in
///       the [15, 20] band — sized from measured shard wall with the
///       test-core doctrine (NOT a copy of the interim single-job 25);
///       the fan-in declares its own (small) budget.
///  AC4  the fan-in: job id `hostile-env` (quality-gate/watchdog wiring
///       unchanged) with the stable name `Hostile ambient env`, needs
///       the matrix + the gh-1551 release pre-checks, `always()` so a
///       failed/canceled shard reaches the aggregate and fails the leg
///       (a needs-skip would wave a red shard through the gate — skipped
///       PACKAGE legs are tolerated, failures are not), the aggregate
///       exits non-zero on any non-success shard result and green-skips
///       out-of-scope diffs in seconds (E3).
///  AC5  REG-1 telemetry wiring: the fan-in downloads the four
///       `hostile-json-shard-*` reports, counts them (a hollow shard
///       must fail the gate — the gh-995 discipline) and runs
///       `check_shard_durations.py --shard-prefix hostile-` so the
///       hostile budgets cannot collide with the pty budgets keyed
///       0..2; `scripts/test_shard_budgets.json` carries
///       `hostile-0..3`; a shard over its budget fails CI with every
///       test green.
///  AC6  evidence uploads ride the gh-1412 one-shot retry (gh-1724: a
///       transient blob-storage failure must not red a tag run).
///  AC7  exactly one `Hostile ambient env` context: the fan-in is the
///       only job with that name and the shard names render per-shard.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

const ci = '.github/workflows/ci.yml';
const budgetsPath = 'scripts/test_shard_budgets.json';
const shardJobId = 'hostile-shards';
const fanInJobId = 'hostile-env';
const requiredContext = 'Hostile ambient env';

/// The poisoned ambient env block, verbatim (the dmtools ai-teammate
/// runner exports these; gh-1198 added FA_PROVIDERS_QUEUE to the same
/// block). #675: an ambient read of any of them must regress loudly.
const poisonedEnv = <String, String>{
  'FA_PROVIDER_TYPE': 'zai',
  'FA_PROVIDER_CONFIG':
      '{"baseUrl":"https://api.z.ai/api/coding/paas/v4","model":"glm-5.3-flash","apiKeyEnvVar":"ZAI_CODE_KEY"}',
  'FAH_PROVIDER': 'zai',
  'FA_PROVIDERS_QUEUE':
      '[{"provider_type":"zai","provider_config":{"baseUrl":"https://api.z.ai/api/coding/paas/v4","model":"glm-5.3-flash","apiKeyEnv":"ZAI_CODE_KEY"}}]',
};

/// Per-shard budget band: the floor clears the degraded-cache setup
/// worst case test-core measured (~14 min, gh-1778) with margin; the
/// ceiling is test-core's own budget (the same suite on the same runner
/// class — hostile runs it WITHOUT the coverage tax, so it can never
/// legitimately need more than test-core). A copy of the interim
/// single-job 25 fails this band.
const minShardTimeoutMinutes = 15;
const maxShardTimeoutMinutes = 20;

YamlMap job(String jobId) {
  final root = loadYaml(read(ci)) as YamlMap;
  final jobs = root['jobs'] as YamlMap;
  final job = jobs[jobId];
  if (job is! YamlMap) throw StateError('job $jobId missing from $ci');
  return job;
}

List<YamlMap> stepsOf(YamlMap job) =>
    (job['steps'] as YamlList).whereType<YamlMap>().toList();

int? jobTimeout(YamlMap job) {
  final v = job['timeout-minutes'];
  return v is int ? v : (v is String ? int.tryParse(v) : null);
}

void main() {
  final root = loadYaml(read(ci)) as YamlMap;
  final jobs = root['jobs'] as YamlMap;
  final fanIn = job(fanInJobId);

  group('AC1 — the shard matrix shape (hostile-shards)', () {
    final shards = job(shardJobId);

    test('the matrix is 4 shards, fail-fast off, on the test-core runner', () {
      final strategy = shards['strategy'] as YamlMap;
      expect(
        strategy['fail-fast'],
        false,
        reason:
            'E2: one shard timing out must not cancel its siblings — '
            'test-core parity; the fan-in aggregates the loud failure',
      );
      final matrix = strategy['matrix'] as YamlMap;
      expect(
        (matrix['shard'] as YamlList).map((s) => s.toString()).toList(),
        ['0', '1', '2', '3'],
        reason:
            'the ticket default (Q2): 4 shards, rebalanced later '
            'from measured durations',
      );
      expect(
        shards['runs-on'],
        'ubuntu-24.04-arm',
        reason:
            'Q1 default: runner-class parity with test-core — the '
            'same suite measurably faster than the single leg\'s '
            'ubuntu-latest x64',
      );
    });

    test(
      'NO job-level scope filter (the ci.yml:951 unrendered-name lesson)',
      () {
        final condition = shards['if']?.toString() ?? '';
        expect(
          condition.contains('needs.changes.outputs'),
          isFalse,
          reason:
              'a path-filtered matrix skip posts the check run with the '
              'LITERAL unrendered matrix name — branch protection can '
              'never match it; the scope fastpass must stay step-level '
              '(the test-core pattern)',
        );
        expect(
          condition,
          contains('needs.release-pending.outputs.pending'),
          reason: 'the gh-1551 empty-schedule-tick skip is preserved',
        );
      },
    );

    test(
      'the scope fastpass is the first step and green-skips out-of-scope',
      () {
        final steps = stepsOf(shards);
        expect(steps.first['name']?.toString(), contains('fastpass'));
        final condition = steps.first['if']?.toString() ?? '';
        expect(condition, contains("needs.changes.outputs.core != 'true'"));
        expect(condition, contains("needs.changes.outputs.shared != 'true'"));
      },
    );

    test('the real steps are scope-gated (checkout runs only in scope)', () {
      for (final step in stepsOf(shards).skip(1)) {
        final condition = step['if']?.toString() ?? '';
        final scoped =
            condition.contains('needs.changes.outputs.core') ||
            condition.contains('needs.changes.outputs.shared');
        expect(
          scoped,
          isTrue,
          reason:
              'step "${step['name'] ?? step['uses']}" must be gated on '
              'the core/shared classifier — out-of-scope PRs pay no '
              'checkout/pub-get cost on the fastpass arm',
        );
      }
    });

    test('the shard command selects through the shard manifest machinery', () {
      final testStep = stepsOf(shards).firstWhere(
        (s) => (s['run'] as String?)?.contains('dart test') ?? false,
      );
      final run = testStep['run'] as String;
      expect(
        run,
        contains('scripts/shard_files.py scripts/test_shards.json'),
        reason:
            'the hostile shards consume the test-core manifest — one '
            'split, weekly rebalanced; a hand-rolled hostile list would '
            'drift (E1/E4)',
      );
      expect(
        run,
        contains('--exclude-tags integration'),
        reason:
            'the union invariant: integration-tagged files still '
            'never run (exactly what the single job ran)',
      );
      expect(
        run,
        contains('scripts/load_drop_retry.sh'),
        reason:
            'the #2331 loopback-ws load-drop heal rides the same '
            'wrapper the other sharded legs use — an arbitrary victim '
            'file must not red a shard',
      );
      expect(
        run,
        contains('dart-hostile-shard-'),
        reason:
            'the dart-json file-reporter output the REG-1 duration '
            'gate consumes',
      );
    });
  });

  group('AC2 — env-poisoning parity', () {
    test('the shard job exports the poisoned block verbatim', () {
      final env = job(shardJobId)['env'];
      expect(env, isA<YamlMap>(), reason: '#675: the hostile block must stay');
      final map = (env as YamlMap).map(
        (k, v) => MapEntry(k.toString(), v.toString()),
      );
      for (final entry in poisonedEnv.entries) {
        expect(
          map[entry.key],
          entry.value,
          reason:
              '${entry.key} must ride the shard env VERBATIM — the env '
              'IS the leg; a changed value silently weakens the '
              '"no test depends on ambient provider env" invariant',
        );
      }
    });

    test('every FA_*/FAH_* key on the fan-in propagates to the shards', () {
      final shardEnv = (job(shardJobId)['env'] as YamlMap).map(
        (k, v) => MapEntry(k.toString(), v.toString()),
      );
      final fanIn = job(fanInJobId);
      final fanInKeys = <String, String>{
        if (fanIn['env'] is YamlMap)
          for (final e in (fanIn['env'] as YamlMap).entries)
            e.key.toString(): e.value.toString(),
        for (final step in stepsOf(fanIn))
          if (step['env'] is YamlMap)
            for (final e in (step['env'] as YamlMap).entries)
              e.key.toString(): e.value.toString(),
      };
      final providerKeys = fanInKeys.keys.where(
        (k) => k.startsWith('FA_') || k.startsWith('FAH_'),
      );
      for (final key in providerKeys) {
        expect(
          shardEnv[key],
          fanInKeys[key],
          reason:
              'provider-related $key exists on $fanInJobId but is not '
              'propagated to the shard matrix with the same value — '
              'the shards would run a DIFFERENT ambient env than the '
              'aggregate claims',
        );
      }
    });
  });

  group('AC3 — timeout doctrine', () {
    test('per-shard budget declared, inside the [15, 20] doctrine band', () {
      final timeout = jobTimeout(job(shardJobId));
      expect(
        timeout,
        isNotNull,
        reason:
            'a hung shard must still be killed loudly (GitHub\'s '
            'default is 360 minutes)',
      );
      expect(
        timeout,
        lessThanOrEqualTo(maxShardTimeoutMinutes),
        reason:
            'the ticket: sized from measured shard wall with the '
            'test-core doctrine (~20), NOT a copy of the interim '
            'single-job 25 — the leg\'s budget becomes a derived, '
            'documented number',
      );
      expect(
        timeout,
        greaterThanOrEqualTo(minShardTimeoutMinutes),
        reason:
            'the floor clears the degraded-cache setup worst case '
            '(test-core needed ~14 min cold on the v1.0.621 release run)',
      );
    });

    test('the fan-in declares its own (small) budget', () {
      final timeout = jobTimeout(job(fanInJobId));
      expect(timeout, isNotNull);
      expect(
        timeout,
        lessThanOrEqualTo(10),
        reason:
            'the fan-in aggregates and gates — it needs minutes, '
            'not the shard budget',
      );
    });
  });

  group(
    'AC4 — the fan-in aggregates (one required context, loud failures)',
    () {
      test('the fan-in keeps the stable required-context name and id', () {
        expect(fanIn['name'], requiredContext);
        expect(
          jobs.keys.map((k) => k.toString()),
          contains(fanInJobId),
          reason:
              'quality-gate needs.hostile-env.result and the watchdog '
              'needs list reference THIS id — renaming it would orphan '
              'the leg (skipped-legs-are-tolerated) silently',
        );
      });

      test('needs the matrix + release pre-checks, runs with always()', () {
        final needs = fanIn['needs'];
        final needsList = needs is YamlList
            ? needs.map((n) => n.toString()).toList()
            : <String>[needs.toString()];
        expect(needsList, containsAll(['hostile-shards', 'changes']));
        final condition = fanIn['if'].toString();
        expect(
          condition,
          contains('always()'),
          reason:
              'a failed/canceled shard must REACH the aggregate — '
              'the default needs-failure skip would turn a red shard '
              'into a tolerated skipped package leg',
        );
        expect(
          condition,
          contains('!cancelled()'),
          reason:
              'gh-2462: a CANCELLED ci.yml run is a NON-VERDICT, never a '
              'failure verdict — under plain always() the fan-in ran on '
              'churn-cancelled runs (runs 49797148440/49798183088), read '
              'needs.hostile-shards.result = cancelled and posted a false '
              'FAILURE on the required context (the #2457 false-park '
              'class). !cancelled() only skips the whole-run cancellation: '
              'a genuinely failed shard on a LIVE run still reaches the '
              'aggregate and fails loudly (E2 keeps its teeth)',
        );
        expect(condition, contains('needs.release-pending.outputs.pending'));
        expect(condition, contains('needs.release-dedupe.outputs.dedupe'));
      });

      test('the aggregate fails the leg on any non-success shard result', () {
        final aggregate = stepsOf(fanIn).firstWhere(
          (s) =>
              (s['run'] as String?)?.contains('needs.hostile-shards.result') ??
              false,
        );
        final run = aggregate['run'] as String;
        expect(
          run,
          contains('needs.changes.outputs.core'),
          reason: 'the #675 scoping moves to the aggregate step',
        );
        expect(run, contains('needs.changes.outputs.shared'));
        expect(
          run,
          contains('!= "success"'),
          reason:
              'E2: one shard timing out while others pass fails the '
              'leg loudly',
        );
      });
    },
  );

  group('AC5 — REG-1 duration telemetry (budgets with teeth)', () {
    test(
      'the fan-in runs check_shard_durations.py with the hostile prefix',
      () {
        final gate = stepsOf(fanIn).firstWhere(
          (s) =>
              (s['run'] as String?)?.contains('check_shard_durations.py') ??
              false,
        );
        final run = gate['run'] as String;
        expect(
          run,
          contains('--shard-prefix hostile-'),
          reason:
              'shard ids parse from the report filename digits — without '
              'the prefix they collide with the pty budgets keyed 0..2 '
              'and the gate reads the WRONG budget (420 s pty seed vs '
              'the hostile wall)',
        );
        expect(
          run,
          contains('dart-hostile-shard-'),
          reason: 'the gate reads the four shard reports',
        );
      },
    );

    test('the gate counts the reports before reading them (hollow-shard '
        'guard)', () {
      final gate = stepsOf(fanIn).firstWhere(
        (s) =>
            (s['run'] as String?)?.contains('check_shard_durations.py') ??
            false,
      );
      expect(
        gate['run'],
        contains('!= "4"'),
        reason:
            'the gh-995 discipline: a report that downloads but '
            'carries nothing — or a missing shard — must fail loudly, '
            'not pass a partial gate',
      );
    });

    test('the hostile budgets are seeded in the ONE budgets file', () {
      final budgets = jsonDecode(read(budgetsPath)) as Map<String, dynamic>;
      final shards = budgets['shards'] as Map<String, dynamic>;
      for (var i = 0; i < 4; i++) {
        final key = 'hostile-$i';
        final value = shards[key];
        expect(
          value,
          isNotNull,
          reason:
              '$key has no budget — an unbudgeted shard that RAN fails '
              'the gate at runtime (a new shard cannot sneak past the '
              'ratchet); seed it here in a reviewed PR',
        );
        expect(
          (value as num).toDouble(),
          greaterThanOrEqualTo(600),
          reason:
              '$key must at least clear the test-core warm wall '
              '(~525 s) — the same suite; below that the gate reds '
              'healthy runs',
        );
        expect(
          value,
          lessThanOrEqualTo(720),
          reason:
              '$key is the measured wall + headroom — above ~2x '
              'the test-core warm wall it stops being a ratchet',
        );
      }
      // The pty budgets stay at or below their 420 s seed — the
      // down-only ratchet (gh-1300 law). gh-2777 tightened them from
      // real post-FA_BIN walls (101.5/140.8/108.6 s, the tightening
      // gh-130's seed instruction calls for); the keys must survive the
      // tightening — a namespace that loses its budgets loses its
      // ratchet — and must never move UP.
      for (var i = 0; i < 3; i++) {
        final key = '$i';
        final value = shards[key];
        expect(
          value,
          isNotNull,
          reason:
              'pty shard $key has no budget — the shared-file ratchet '
              'lost a namespace; restore it in a reviewed PR',
        );
        expect(
          (value as num).toDouble(),
          lessThanOrEqualTo(420.0),
          reason:
              'pty shard $key budget rose above its 420 s seed — '
              'budgets only move DOWN via optimization PRs (gh-1300 '
              'law); raising requires a hand-edited reviewed PR with a '
              'written justification',
        );
      }
    });

    test(
      'the prefix actually namespaces the budget key (collision probe)',
      () async {
        // A synthetic shard report with a 500 s wall against a two-key
        // budgets fixture (hostile-0: 630 = the real hostile seed, "0":
        // 420 = the real pty seed). With the prefix the gate keys the
        // report hostile-0 and passes; without it the report parses to
        // id "0", reads the pty budget and fails — proving ids cannot
        // silently cross-wire between legs sharing the budgets file.
        // (The real-file invocation is pinned separately: the budgets
        // test above asserts the real keys, the YAML guard asserts the
        // CI step passes --shard-prefix hostile-.)
        final dir = await Directory.systemTemp.createTemp('gh-2773-wall-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final report = File('${dir.path}/dart-hostile-shard-0.json');
        report.writeAsStringSync(
          [
            '{"type":"suite","suite":{"id":1,"path":"test/x_test.dart"}}',
            '{"type":"testStart","test":{"id":2,"suiteID":1,"name":"x"},"time":0}',
            '{"type":"testDone","testID":2,"time":500000}',
            '',
          ].join('\n'),
        );
        final budgets = File('${dir.path}/budgets.json');
        // Single-key fixture: the gate fails any budgeted shard that did
        // not run (the full-leg contract), so the probe carries only the
        // hostile key. The collision is proven by the WITHOUT-prefix run:
        // the same report parses to bare "0" — the pty leg's id space —
        // and misses the hostile key entirely.
        budgets.writeAsStringSync(
          jsonEncode({
            'warn_fraction': 0.9,
            'shards': {'hostile-0': 630.0},
          }),
        );
        Future<int> runGate(List<String> extra) async {
          final proc = await Process.run('python3', [
            'scripts/check_shard_durations.py',
            '--budgets',
            budgets.path,
            ...extra,
            report.path,
          ]);
          return proc.exitCode;
        }

        expect(
          await runGate(['--shard-prefix', 'hostile-']),
          0,
          reason:
              'a 500 s wall sits under the hostile-0 budget (630 s) — '
              'the gate must pass healthy shards',
        );
        expect(
          await runGate([]),
          isNot(0),
          reason:
              'WITHOUT the prefix the report parses to id "0" — the pty '
              'budget (420 s) — and fails: the prefix is what keeps the '
              'two legs out of each other\'s budgets',
        );

        // REG-1: a wall over the hostile budget fails even though every
        // test "passed" (the report carries no failures).
        report.writeAsStringSync(
          [
            '{"type":"suite","suite":{"id":1,"path":"test/x_test.dart"}}',
            '{"type":"testStart","test":{"id":2,"suiteID":1,"name":"x"},"time":0}',
            '{"type":"testDone","testID":2,"time":700000}',
            '',
          ].join('\n'),
        );
        expect(
          await runGate(['--shard-prefix', 'hostile-']),
          isNot(0),
          reason:
              'a shard exceeding its doctrine-band budget fails the '
              'gate with every test green — the REG-1 guard blocks the '
              'merge even when UT/IT/E2E are green',
        );
      },
    );
  });

  group('AC6 — evidence uploads ride the gh-1412 retry', () {
    test('the shard json upload has a bounded retry twin', () {
      final steps = stepsOf(job(shardJobId));
      final uploads = steps
          .where(
            (s) => (s['uses']?.toString() ?? '').startsWith(
              'actions/upload-artifact@',
            ),
          )
          .toList();
      expect(uploads.length, 2, reason: 'primary + gh-1412 retry');
      expect(
        (uploads.last['if'] ?? '').toString(),
        contains("steps."),
        reason: 'the retry keys on the primary upload step id',
      );
      expect(
        (uploads.last['with'] as YamlMap)['overwrite'],
        true,
        reason:
            'gh-1724: a failed attempt leaves the artifact '
            'half-registered — without overwrite the retry dies on '
            '"already exists"',
      );
    });
  });

  group('AC7 — exactly one Hostile ambient env context', () {
    test('no other job claims the required-context name', () {
      final names = [
        for (final j in jobs.entries)
          if (j.value is YamlMap) (j.value as YamlMap)['name']?.toString(),
      ];
      expect(
        names.where((n) => n == requiredContext),
        hasLength(1),
        reason:
            'branch protection requires ONE "Hostile ambient env" '
            'check context — a second job with the same name reports a '
            'duplicate context and the matrix names must stay distinct',
      );
    });

    test('the shard names render per-shard (never the literal unrendered '
        'form in a job that could skip)', () {
      expect(
        job(shardJobId)['name'],
        contains(r'${{ matrix.shard }}'),
        reason:
            'the matrix renders the shard names — the fan-in owns '
            'the stable name',
      );
    });
  });
}
