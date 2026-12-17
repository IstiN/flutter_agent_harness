// gh-2074 — the daily-publish `play` leg (build-mobile.yml) went red on
// three Android jobs when a GitHub release-download brownout served 504
// pages to package:sqlite3's native-assets hook, which hashes the response
// body without honoring the HTTP status (released 3.7.0; 3.9.1 gained the
// check but has no retry). The hook then reports the 504 page's constant
// hash (bef140a1…) as a "Hash of downloaded file … mismatch" and exits 255
// mid-build. ci.yml solved this exact failure class for itself on
// 2026-09-21 by caching .dart_tool/hooks_runner/shared — the comment there
// names the same brownout signature — but build-mobile.yml never received
// that protection, and a mobile lane job has no cache to fall back on.
//
// The cure follows the repo's two established patterns for unretryable
// mid-build downloads (gh-1655/gh-1757 bounded-retry pre-install + the
// ci.yml hooks-shared cache):
//  AC1  scripts/sqlite3_hook_prewarm.dart exists and is the safe fetcher:
//       checks the HTTP status BEFORE hashing (the exact upstream root
//       cause), retries with backoff, verifies SHA-256 against the pin,
//       skips idempotently on a verified cache hit, writes tmp+rename, and
//       fails LOUDLY (::error::) after the last attempt,
//  AC2  every build-mobile.yml job that builds an Android APK/AAB restores
//       the hooks-shared cache (both roots) BEFORE its first hook-consuming
//       step and pre-warms the flutter_app android assets AFTER
//       flutter-pub-get and BEFORE its build step,
//  AC3  the assert-builtin-skills gate — the step that failed first in the
//       AAB job (a root `dart run` executes hooks for the whole package
//       graph) — pre-warms the root host assets between its pub get and
//       the verify run,
//  AC4  ci.yml keeps its own hooks-shared cache (the 2026-09-21 protection
//       must not rot while this guard exists),
//  AC5  the live hook-reuse layout (shared/sqlite3/build/download-<hash8>)
//       is pinned by the script unit test — this guard only asserts the
//       wiring, the byte-level behavior lives in
//       test/scripts/sqlite3_hook_prewarm_test.dart,
//  AC6  every ci.yml hosted lane whose first hook consumer is a plain dart
//       command carries the hooks-shared cache and the pre-warm step after
//       pub get and before that first consumer. The 2026-11-09 rework run
//       red'd FOUR such lanes on one brownout window: binaries-pr
//       (macos-x64 `dart build cli`, exit 255), hostile-env (`dart test`,
//       exit 65), pty-visual (the fa-boot prewarm, exit 255), and the
//       structural twins stayed exposed (test-core, integration-mock,
//       fa-aot-build, pty-integration-linux),
//  AC7  EVERY pre-warm invocation is hook-free (`dart --disable-dart-dev`):
//       a plain `dart run` inside a package executes the whole package
//       graph's build hooks BEFORE main() — proven live on 2026-11-09, a
//       brownout + cold cache killed the pre-warm step before it could
//       pre-warm (chicken-and-egg). --disable-dart-dev skips the pub run
//       machinery; the script stays self-contained (no package: imports,
//       pinned by the script unit test) so that mode can load it.
//
// gh-2072 migration note (review round 2): the CI prewarm wiring moved to
// the shared composite action (./.github/actions/sqlite3-native-assets-
// prewarm → scripts/sqlite3_native_assets_prewarm.dart), guarded by
// test/ci_sqlite3_prewarm_guard_test.dart (AC1–AC8).
//
// gh-2729 completion: the last legacy caller — the assert-builtin-skills
// gate (AC3) — lost an ~8.3-minute release-download brownout on producer
// run 48396021726 (the legacy script's 3 attempts × 60s ≈ 3.5 min budget
// exhausted, both v1.0.865 desktop builds died at the gate, the train
// published without the macOS app set, and the gh-2718 gate red'd the
// train). The gate now prewarms through the shared composite (8 attempts,
// exponential backoff ≈ 10-minute window) and the legacy script keeps
// ZERO CI callers: it survives as a standalone, unit-tested fetcher
// (AC1 + test/scripts/sqlite3_hook_prewarm_test.dart). This guard keeps
// the fetcher safety surface (AC1) and the hooks-shared cache restores
// (AC2/AC4/AC6); AC3 pins the composite placement inside the gate and AC7
// pins the zero-legacy-caller split.
//
// Deliberately YAML-level asserts (the static-pattern style of
// ci_android_ndk_preinstall_guard_test.dart / ci_pub_get_retry_guard_
// test.dart — a future build job that drops the cache or the pre-warm is a
// test red here, not a silent return to the download roulette).
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

const scriptPath = 'scripts/sqlite3_hook_prewarm.dart';
const actionPath = '.github/actions/assert-builtin-skills/action.yml';
const mobilePath = '.github/workflows/build-mobile.yml';
const ciPath = '.github/workflows/ci.yml';

/// The build-mobile.yml jobs that build an Android APK/AAB (the play leg's
/// failing jobs in gh-2074: Build Android AAB + the god/store APK matrix).
const androidBuildJobs = ['build-android', 'build-android-apks'];

/// Every `steps:` entry of every job in [workflowPath] keyed by job id.
Map<String, List<YamlMap>> stepsPerJob(String workflowPath) {
  final root = loadYaml(read(workflowPath)) as YamlMap;
  final jobs = root['jobs'] as YamlMap;
  final out = <String, List<YamlMap>>{};
  for (final MapEntry(:key, :value) in jobs.entries) {
    final steps = (value as YamlMap)['steps'];
    if (steps is! YamlList) continue;
    out[key as String] = [
      for (final s in steps)
        if (s is YamlMap) s,
    ];
  }
  return out;
}

int stepIndexByPredicate(
  List<YamlMap> steps,
  bool Function(YamlMap) test,
  String what,
) {
  for (var i = 0; i < steps.length; i++) {
    if (test(steps[i])) return i;
  }
  return -1;
}

bool isCacheStep(YamlMap step) =>
    step['uses'] is String &&
    (step['uses'] as String).startsWith('actions/cache@') &&
    ((step['with'] as YamlMap?)?['key'] as String? ?? '').startsWith(
      'hooks-shared-mobile-',
    );

bool isPubGetStep(YamlMap step) =>
    step['uses'] == './.github/actions/flutter-pub-get';

bool isPrewarmStep(YamlMap step) {
  final run = step['run'];
  return run is String && run.contains('scripts/sqlite3_hook_prewarm.dart');
}

const prewarmComposite = './.github/actions/sqlite3-native-assets-prewarm';

bool isCompositePrewarmStep(YamlMap step) => step['uses'] == prewarmComposite;

bool isCiHooksCacheStep(YamlMap step) =>
    step['uses'] is String &&
    (step['uses'] as String).startsWith('actions/cache@') &&
    ((step['with'] as YamlMap?)?['key'] as String? ?? '').startsWith(
      'hooks-shared-',
    );

bool isDartPubGetStep(YamlMap step) {
  final run = step['run'];
  return run is String && run.contains('dart pub get');
}

/// The first hook-consuming command of each ci.yml lane (the step that
/// must never be the first download site). `dart test` / `dart build cli`
/// compile the package graph's native assets; `dart bin/fah.dart` boots
/// the CLI through the same machinery.
const ciHookConsumerLanes = <String, String>{
  'test-core': 'dart test',
  'integration-mock': 'dart bin/fah.dart',
  // gh-2773: the hostile leg's `dart test` lane is the shard matrix now
  // (`hostile-shards`); the `hostile-env` fan-in runs only the python
  // duration gate and builds no hooks.
  'hostile-shards': 'dart test',
  'fa-aot-build': 'dart build cli',
  'pty-integration-linux': 'dart test',
  'pty-visual': 'dart bin/fah.dart',
  'binaries-pr': 'dart build cli',
};

void main() {
  test('AC1: the pre-warm script exists and is the safe fetcher', () {
    final script = read(scriptPath);
    // The upstream root cause: hashing a body without checking the status.
    expect(
      script,
      contains('statusCode'),
      reason: 'the fetcher must gate on the HTTP status before hashing',
    );
    // Bounded retry with backoff (the gh-1655 pattern).
    expect(
      script,
      contains('attempts'),
      reason: 'downloads must be bounded-retried, never single-shot',
    );
    expect(
      script.contains('sleep(') || script.contains('.delayed('),
      isTrue,
      reason: 'retries must back off between attempts',
    );
    // SHA-256 verification against the pin before any cache write.
    expect(script, contains('sha256'));
    expect(
      script.contains('expectedSha256') || script.contains('expected'),
      isTrue,
      reason: 'downloads must be verified against the pinned hash',
    );
    // Idempotence: a verified cache hit performs no fetch.
    expect(script, contains('existsSync'));
    // Torn-write safety: download to a .tmp sibling, then rename.
    expect(script, contains('.tmp'));
    expect(script, contains('rename'));
    // Loud failure for humans scanning CI logs.
    expect(script, contains('::error::'));
  });

  for (final job in androidBuildJobs) {
    group('AC2: build-mobile.yml $job', () {
      final steps = stepsPerJob(mobilePath)[job]!;

      test('restores the hooks-shared cache for both roots', () {
        final cacheIdx = stepIndexByPredicate(steps, isCacheStep, 'cache');
        expect(
          cacheIdx,
          greaterThanOrEqualTo(0),
          reason:
              '$job must restore .dart_tool/hooks_runner/shared (both roots)',
        );
        final cache = steps[cacheIdx];
        final opts = cache['with'] as YamlMap;
        final path = opts['path'];
        final pathText = path is YamlList
            ? path.join('\n')
            : (path as String?) ?? '';
        expect(
          pathText,
          contains('.dart_tool/hooks_runner/shared'),
          reason: 'the root package assets (assert gate dart run)',
        );
        expect(
          pathText,
          contains('flutter_app/.dart_tool/hooks_runner/shared'),
          reason: 'the flutter_app android assets (APK/AAB builds)',
        );
        expect(
          (opts['restore-keys'] as String?) ?? '',
          startsWith('hooks-shared-mobile-'),
          reason:
              'prefix restore-keys keep the cache warm across lockfile bumps',
        );
      });
      test('pre-warms flutter_app android assets after pub get, before build '
          '(composite — gh-2072 migration)', () {
        final cacheIdx = stepIndexByPredicate(steps, isCacheStep, 'cache');
        final assertIdx = stepIndexByPredicate(
          steps,
          (s) => s['uses'] == './.github/actions/assert-builtin-skills',
          'assert-builtin-skills',
        );
        final pubGetIdx = stepIndexByPredicate(
          steps,
          isPubGetStep,
          'flutter-pub-get',
        );
        final prewarmIdx = stepIndexByPredicate(
          steps,
          isCompositePrewarmStep,
          'composite prewarm',
        );
        final buildIdx = stepIndexByPredicate(
          steps,
          (s) =>
              (s['name'] as String?) == 'Build Android AAB' ||
              (s['name'] as String?) == 'Build flavor APK',
          'build step',
        );
        expect(
          prewarmIdx,
          greaterThanOrEqualTo(0),
          reason:
              '$job must pre-warm the sqlite3 hook assets through '
              '$prewarmComposite (gh-2072 moved the wiring there — the '
              'legacy scripts/sqlite3_hook_prewarm.dart run-step is '
              'gone: two back-to-back prewarms writing the same cache '
              'layout made the second a guaranteed no-op)',
        );
        expect(
          prewarmIdx,
          greaterThan(pubGetIdx),
          reason:
              'the pre-warm reads flutter_app/.dart_tool/package_config.json '
              '— it can only run after the resolution step',
        );
        expect(
          prewarmIdx,
          lessThan(buildIdx),
          reason: 'the build must never be the first hook-download site',
        );
        expect(
          cacheIdx,
          lessThan(assertIdx),
          reason:
              'the assert gate runs a root dart run (hook consumer) — the '
              'cache restore must land before it',
        );
        // The legacy script's `--package flutter_app --targets android`
        // shape lives on as the composite's `with:` block — the
        // cross-target invocation must keep naming the package root it
        // actually resolves (the `.` default hard-fails here) and the
        // APK ABI keyword the build produces.
        final withMap = steps[prewarmIdx]['with'] as YamlMap?;
        expect(
          withMap?['package-roots'],
          'flutter_app',
          reason:
              '$job resolves ONLY flutter_app — the prewarm must '
              'declare that root explicitly (gh-2072 review threads 3/4)',
        );
        expect(
          '${withMap?['targets'] ?? ''}',
          'android',
          reason:
              '$job builds the APK ABIs — the prewarm must request '
              'the `android` triple, not the host-auto default',
        );
      });
    });
  }

  test('AC3: assert-builtin-skills pre-warms the root host assets', () {
    final steps =
        ((loadYaml(read(actionPath)) as YamlMap)['runs'] as YamlMap)['steps']
            as YamlList;
    final list = [
      for (final s in steps)
        if (s is YamlMap) s,
    ];
    int runIndexOf(String needle) {
      for (var i = 0; i < list.length; i++) {
        if ('${list[i]['run'] ?? ''}'.contains(needle)) return i;
      }
      return -1;
    }

    final pubGetIdx = runIndexOf('dart pub get');
    final verifyIdx = runIndexOf('dart run scripts/verify_builtin_skills.dart');
    final prewarmSteps = [
      for (var i = 0; i < list.length; i++)
        if (list[i]['uses'] == prewarmComposite) i,
    ];
    expect(
      prewarmSteps,
      hasLength(1),
      reason:
          'the gate executes build hooks for the whole root package graph — '
          'it must pre-warm through $prewarmComposite before the first dart '
          'run (gh-2729: the legacy sqlite3_hook_prewarm.dart budget, 3 '
          'attempts ≈ 3.5 min, lost the ~8.3-minute v1.0.865 brownout on '
          'producer run 48396021726 — both desktop builds died at the '
          'gate)',
    );
    final prewarmIdx = prewarmSteps.single;
    expect(
      prewarmIdx,
      greaterThan(pubGetIdx),
      reason: 'the pre-warm needs the root package_config.json',
    );
    expect(
      prewarmIdx,
      lessThan(verifyIdx),
      reason: 'the verify dart run must not be the first download site',
    );
    // Explicit roots/targets per the gh-2072 review threads 3/4 convention:
    // name the package root it actually resolves (the repo root) and the
    // consumer it actually covers (the gate's host dart run — host-auto,
    // never a build-arch guess; the desktop build legs prewarm their own
    // <arch>-macos targets separately).
    final withMap = list[prewarmIdx]['with'] as YamlMap?;
    expect(
      withMap?['package-roots'],
      '.',
      reason: 'the gate resolves the ROOT package graph — declare it',
    );
    expect(
      '${withMap?['targets'] ?? ''}',
      'auto',
      reason:
          'the gate\'s hook consumer is a host dart run — host-auto '
          'targets, not a build-arch guess',
    );
    // No legacy-script invocation may ride this gate anymore: its
    // 3-attempt ≈ 3.5-min budget is below the measured storm class.
    final legacyLines = [
      for (final line in read(actionPath).split('\n'))
        if (!line.trimLeft().startsWith('#') &&
            line.contains('scripts/sqlite3_hook_prewarm.dart'))
          line,
    ];
    expect(
      legacyLines,
      isEmpty,
      reason:
          'assert-builtin-skills must prewarm through $prewarmComposite — '
          'the legacy sqlite3_hook_prewarm.dart budget cannot cover the '
          'measured egress-storm class (gh-2729)',
    );
  });

  test('AC4: ci.yml keeps its 2026-09-21 hooks-shared cache', () {
    final ci = read(ciPath);
    expect(
      ci,
      contains('hooks-shared-'),
      reason: 'the ci.yml brownout cache must not regress',
    );
    expect(ci, contains('.dart_tool/hooks_runner/shared'));
  });

  // The 2026-11-09 rework run: one brownout window red'd binaries-pr
  // (macos-x64), hostile-env and pty-visual — every one a lane whose FIRST
  // hook consumer ran bare against a cold cache. The structural twins
  // (test-core, integration-mock, fa-aot-build, pty-integration-linux)
  // share the identical wiring shape and stay pinned here so the next
  // brownout cannot pick them off one lane at a time.
  ciHookConsumerLanes.forEach((job, consumerMarker) {
    group('AC6: ci.yml $job', () {
      final steps = stepsPerJob(ciPath)[job]!;

      test('restores the hooks-shared cache and pre-warms the host asset '
          'after pub get, before $consumerMarker', () {
        final cacheIdx = stepIndexByPredicate(
          steps,
          isCiHooksCacheStep,
          'hooks cache',
        );
        final prewarmIdx = stepIndexByPredicate(
          steps,
          isCompositePrewarmStep,
          'composite prewarm',
        );
        // The LAST pub get (pty-visual runs a root `dart pub get` after the
        // flutter-pub-get action; fa-aot-build restores its cache BEFORE
        // pub get — the pre-warm must land after both either way).
        var lastPubGetIdx = -1;
        for (var i = 0; i < steps.length; i++) {
          if (isDartPubGetStep(steps[i])) lastPubGetIdx = i;
        }
        final consumerIdx = stepIndexByPredicate(steps, (s) {
          final run = s['run'];
          return run is String && run.contains(consumerMarker);
        }, 'first hook consumer ($consumerMarker)');

        expect(
          cacheIdx,
          greaterThanOrEqualTo(0),
          reason: '$job must restore .dart_tool/hooks_runner/shared',
        );
        expect(
          prewarmIdx,
          greaterThanOrEqualTo(0),
          reason: '$job must pre-warm the sqlite3 host asset',
        );
        expect(
          prewarmIdx,
          greaterThan(lastPubGetIdx),
          reason: 'the pre-warm reads .dart_tool/package_config.json',
        );
        expect(
          prewarmIdx,
          greaterThan(cacheIdx),
          reason: 'a warm cache hit must make the pre-warm a no-op',
        );
        expect(
          consumerIdx,
          greaterThan(prewarmIdx),
          reason:
              '$consumerMarker must never be the first download site — '
              'the pre-warm owns the bounded retries',
        );
        // The legacy script's `--package . --targets host` shape lives on
        // as the composite's DEFAULTS: no `with:` block means the repo
        // root's package config and the runner's own platform — exactly
        // what these lanes consume. An explicit override here would move
        // the prewarm off the root graph it must protect.
        final withMap = steps[prewarmIdx]['with'];
        expect(
          withMap,
          anyOf(isNull, isA<YamlMap>()),
          reason:
              '$job prewarms the ROOT graph for the HOST platform — '
              'leave the composite defaults in place (package-roots `.`, '
              'targets `auto`)',
        );
        if (withMap is YamlMap) {
          expect(
            '${withMap['targets'] ?? 'auto'}',
            'auto',
            reason:
                '$job builds for the machine it runs on — the prewarm '
                'must stay on the `auto` (host) target',
          );
        }
      });
    });
  });

  test('AC7: one implementation per caller — the composite owns CI '
      'prewarm wiring, the legacy script survives only where a plain '
      'run needs it, and every invocation stays hook-free', () {
    // 1. The remaining LEGACY-script invocations in .github must be
    //    hook-free (`--disable-dart-dev`): a plain `dart run` executes
    //    the whole package graph's build hooks BEFORE main() — proven
    //    live on 2026-11-09, a brownout + cold cache killed the pre-warm
    //    step before it could pre-warm (chicken-and-egg).
    for (final path in [ciPath, mobilePath, actionPath]) {
      final lines = read(path).split('\n');
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        final isComment = line.trimLeft().startsWith('#');
        if (!isComment &&
            line.contains('scripts/sqlite3_hook_prewarm.dart') &&
            line.contains('dart ')) {
          expect(
            lines[i],
            contains('--disable-dart-dev'),
            reason:
                '$path:${i + 1} runs the legacy pre-warm with the pub '
                'machinery — the hook fires before main() and a brownout '
                'kills the pre-warm before it can pre-warm',
          );
        }
      }
    }
    // 2. The assert-builtin-skills gate rides the composite too (gh-2729:
    //    the legacy script's 3-attempt ≈ 3.5-min default budget lost the
    //    ~8.3-minute v1.0.865 release-download brownout on producer run
    //    48396021726 — both desktop builds died at the gate and the train
    //    published without the macOS app set). The legacy script keeps
    //    ZERO CI callers and survives as a standalone, unit-tested
    //    fetcher — a deliberate retirement decision recorded here, per
    //    this guard's own last-caller clause.
    expect(
      RegExp(
        r'dart --disable-dart-dev scripts/sqlite3_hook_prewarm\.dart',
      ).allMatches(read(actionPath)),
      isEmpty,
      reason:
          'assert-builtin-skills must prewarm through $prewarmComposite '
          '(gh-2729) — the legacy budget cannot cover the measured storm '
          'class',
    );
    final actionSteps =
        ((loadYaml(read(actionPath)) as YamlMap)['runs'] as YamlMap)['steps']
            as YamlList;
    expect(
      [
        for (final s in actionSteps)
          if (s is YamlMap) s['uses'],
      ],
      contains(prewarmComposite),
      reason: 'the gate prewarms through the one shared CI implementation',
    );
    // 3. ci.yml and build-mobile.yml carry NO legacy run-steps: the
    //    composite is the single CI implementation (gh-2072 round-1
    //    thread 16 dedupe, round-2 thread 4; placement is enforced by
    //    test/ci_sqlite3_prewarm_guard_test.dart AC3–AC8). A legacy step
    //    re-appearing next to the composite would be a silent no-op twin.
    for (final path in [ciPath, mobilePath]) {
      final legacyRunSteps = [
        for (final line in read(path).split('\n'))
          if (!line.trimLeft().startsWith('#') &&
              line.contains('scripts/sqlite3_hook_prewarm.dart'))
            line,
      ];
      expect(
        legacyRunSteps,
        isEmpty,
        reason:
            '$path must prewarm through $prewarmComposite — a legacy '
            'scripts/sqlite3_hook_prewarm.dart run-step beside it would '
            'run two prewarms back-to-back writing the same cache layout '
            '(the second a guaranteed no-op)',
      );
    }
    // 4. The composite keeps the hook-free discipline: it copies the
    //    script OUT of the package (RUNNER_TEMP — no package config, so
    //    `dart <copy>` never executes package build hooks) and invokes
    //    the copy directly.
    final action = read(
      '.github/actions/sqlite3-native-assets-prewarm/action.yml',
    );
    expect(
      action,
      contains(
        r'SCRIPT_COPY="$RUNNER_TEMP/fa-sqlite3-native-assets-prewarm.dart"',
      ),
      reason:
          'the composite must run the script from a packageless copy '
          '— in-package `dart run` executes the graph\'s build hooks '
          'before main() (the gh-2074 chicken-and-egg)',
    );
    expect(
      action,
      contains(r'cp scripts/sqlite3_native_assets_prewarm.dart "$SCRIPT_COPY"'),
      reason:
          'the composite must copy the script to that packageless '
          'path before invoking it',
    );
    expect(
      action,
      contains(r'"$DART_BIN" "$SCRIPT_COPY"'),
      reason:
          'the composite must invoke the script copy directly '
          '(`dart <path>`, not `dart run`) — same hook-free discipline',
    );
  });
}
