// gh-274 — the daily-publish `play` leg red'd AGAIN at the same
// "Build Android APK (god)" job that gh-2736 hardened (run
// 49725828205, job 153181848470), and this time the gh-2736 bounded
// build-retry lost the race: a Maven Central 429 (Too Many Requests)
// window on the runner's egress IP outlived the 3-attempt / 60s+120s
// ride-out (~3.5 min; attempts 2–3 each died in ~5s on the same
// first-touch download), so `assembleGodRelease` failed 3× and the leg
// self-filed this issue. The throttled artifact is the settings-plugin
// classpath marker/jar org.jetbrains.kotlin.android.gradle.plugin:2.3.20
// (pinned in flutter_app/android/settings.gradle.kts; applied mid-build
// by the four pub plugins that still ship their own KGP under
// android.builtInKotlin=false) — exactly the one Gradle artifact the
// restored setup-java Gradle cache does not carry, so every fresh runner
// first-touches it FROM the build, and Gradle answers one 4xx by
// DISABLING the mavenCentral repository for the rest of the invocation
// ("Repository MavenRepo is disabled due to earlier error"), killing
// :app_links:compileReleaseJavaWithJavac on the next resolution
// (io.flutter:flutter_embedding_release).
//
// The cure rides the same valve shape as gh-1655/gh-1757/gh-2072/gh-2736
// ("one unretryable mid-build download reds the leg" → bounded retry
// OUTSIDE the unretryable path) but at the right granularity: the retry
// unit must be the CHEAP resolution (`./gradlew help` — seconds per
// attempt), not the minutes-long full build. `.github/actions/
// android-gradle-build-retry` gains a classpath prewarm step BEFORE the
// build loop — 5 attempts with a 30/60/120/240s backoff ladder
// (≈ 8 min of ride-out vs the old ~3.5) — so the build loop never
// touches the classpath downloads at all, and one shared action keeps
// every Gradle-driving build site (AAB lane + both flavor-APK matrix
// jobs) covered with no way to drift.
//
// Deliberately script-level asserts (the ci_android_gradle_retry_guard_
// test.dart static pattern — a refactor that drops the prewarm, shrinks
// its ride-out back under a real rate-limit window, or inverts the
// bootstrap order must red here, not silently re-open the roulette):
//  AC1  a prewarm step exists and runs `./gradlew help` BEFORE the
//       build command executes,
//  AC2  the bootstrap comes first: the gitignored flutter-tool-injected
//       files (android/gradlew, android/local.properties) are generated
//       via `flutter build apk --config-only` — which returns BEFORE
//       invoking Gradle — because they otherwise materialize only
//       mid-build and a bare `./gradlew` call cannot exist before them,
//  AC3  the prewarm loop is BOUNDED (5 attempts) with the full
//       minutes-scale 30/60/120/240s backoff ladder — milliseconds-scale
//       retries re-enter the window and die inside it exactly like the
//       flutter tool's 100ms re-entry did,
//  AC4  budget exhaustion fails LOUDLY (::error:: annotation, non-zero
//       exit) — never a silent drop into the bare build,
//  AC5  a non-Flutter working-directory skips the prewarm with a
//       ::notice:: instead of failing the action.
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

const actionPath = '.github/actions/android-gradle-build-retry/action.yml';

/// The joined `run:` scripts of the action's composite steps, in order —
/// indexing within THIS (not the raw file) so prose in name/description
/// blocks can never satisfy an ordering assert.
String runScripts() {
  final action = loadYaml(read(actionPath)) as YamlMap;
  final steps = ((action['runs'] as YamlMap)['steps'] as YamlList)
      .map((s) => s as YamlMap)
      .where((s) => s['run'] is String)
      .map((s) => s['run'] as String)
      .toList();
  expect(steps, isNotEmpty, reason: '$actionPath lost its composite run steps');
  return steps.join('\n');
}

void main() {
  test(
    'gh-274 AC1/AC2: the action prewarms the gradle classpath before building',
    () {
      final script = runScripts();
      final prewarmAt = script.indexOf('./gradlew help');
      expect(
        prewarmAt,
        greaterThanOrEqualTo(0),
        reason:
            '$actionPath lost the Gradle classpath prewarm — every build '
            'first-touches the settings-plugin classpath downloads '
            '(org.jetbrains.kotlin.android.gradle.plugin per '
            'settings.gradle.kts) mid-build with no retry inside Gradle, '
            'and one 429 disables the repository for the whole invocation '
            '(gh-274). Restore the `./gradlew help` prewarm step.',
      );
      final buildAt = script.indexOf('bash -ec "\$BUILD_COMMAND"');
      expect(
        buildAt,
        greaterThanOrEqualTo(0),
        reason: '$actionPath lost the gh-2736 build loop',
      );
      expect(
        prewarmAt,
        lessThan(buildAt),
        reason:
            'the prewarm must run BEFORE the build command — after it, the '
            'build still first-touches the classpath downloads bare and '
            'the prewarm warms nothing the build needed (gh-274)',
      );
      // AC2: bootstrap the gitignored wrapper/local.properties through the
      // flutter tool itself — it injects them only mid-build otherwise
      // (gradle_utils injectGradleWrapperIfNeeded), and --config-only
      // generates them and returns before invoking Gradle.
      final bootstrapAt = script.indexOf('flutter build apk --config-only');
      expect(
        bootstrapAt,
        greaterThanOrEqualTo(0),
        reason:
            '$actionPath must bootstrap the gitignored android/gradlew + '
            'local.properties via `flutter build apk --config-only` '
            '(the flutter tool materializes them only mid-build) — a bare '
            '`./gradlew` call fails on a fresh runner where both files do '
            'not exist in the checkout',
      );
      expect(
        bootstrapAt,
        lessThan(prewarmAt),
        reason:
            'the --config-only bootstrap must come BEFORE `gradlew help` — '
            'the wrapper script and local.properties (flutter.sdk) it '
            'generates are the prewarm\'s own prerequisites',
      );
    },
  );

  test(
    'gh-274 AC3: the prewarm loop is bounded with a minutes-scale backoff ladder',
    () {
      final script = runScripts();
      expect(
        script,
        contains('for prewarm_attempt in 1 2 3 4 5 6'),
        reason:
            'the classpath prewarm must be BOUNDED (6 attempts) — an '
            'unbounded loop can wedge the leg against a dead mirror; a '
            'single-shot loop re-opens the gh-274 roulette',
      );
      // gh-2736's 60s+120s ladder rides out ~3.5 min total and LOST the
      // race against a >4 min Maven Central 429 window — the prewarm
      // ladder must cover at least ~8 min of ride-out.
      // gh-2905 rework (Build Android APK (debug), run 53074328222): the
      // window GREW again — every one of the 5 attempts rode a Maven
      // Central 429 (`kotlin-gradle-plugins-bom-2.2.20.pom` HEAD → 429)
      // across the full 30/60/120/240s ladder (02:21→02:29, >8.7 min),
      // so the ride-out budget itself must now exceed that window: the
      // 480s rung lifts the ladder to ≈ 15.5 min of ride-out.
      for (final backoff in [
        'sleep 30',
        'sleep 60',
        'sleep 120',
        'sleep 240',
        'sleep 480',
      ]) {
        expect(
          script,
          contains(backoff),
          reason:
              'the prewarm backoff ladder is missing `$backoff` — every '
              'rung of the 30/60/120/240s ladder is ride-out budget '
              'against the rate-limit window that outlived gh-2736\'s '
              'shorter ladder (gh-274)',
        );
      }
    },
  );

  test('gh-274 AC4: prewarm budget exhaustion fails loudly', () {
    final script = runScripts();
    expect(
      script,
      contains('classpath prewarm failed after 6 attempts'),
      reason:
          'the prewarm must name its budget exhaustion distinctly from '
          'the gh-2736 build-loop failure — an operator reading the red '
          'leg must see WHICH bounded loop spent its budget',
    );
    final prewarmStart = script.indexOf('./gradlew help');
    final loudAt = script.indexOf('::error::classpath prewarm');
    expect(
      loudAt,
      greaterThan(prewarmStart),
      reason:
          'budget exhaustion must emit a ::error:: annotation — a silent '
          'non-zero exit reads as an ordinary build failure instead of '
          'the rate-limit diagnosis (gh-274)',
    );
  });

  test('gh-274 AC5: a non-Flutter working-directory skips the prewarm', () {
    final script = runScripts();
    final skipAt = script.indexOf('gradle classpath prewarm skipped');
    expect(
      skipAt,
      greaterThanOrEqualTo(0),
      reason:
          'the prewarm must skip with a ::notice:: when the action\'s '
          'working-directory carries no android/ project — a future '
          'non-Flutter consumer must not inherit a hard gradle '
          'bootstrap requirement',
    );
    expect(
      script,
      contains('::notice::'),
      reason: 'the skip path must be observable in the job log',
    );
  });

  test(
    'gh-2894 AC6: retried prewarm attempts bypass the cached artifact-missing verdict',
    () {
      final script = runScripts();
      // gh-274 rode out 429-class rate-limit windows, but the Build
      // Android APK (debug) red (run 53042051019) exposed the OTHER
      // failure class: a 404-class `Could not find trove4j-1.0
      // .20181211.jar` verdict. Gradle CACHES artifact-missing results
      // per repository for 24h, so every plain `./gradlew help`
      // re-invocation answers from the poisoned cache in ~1s (attempt 1
      // took 41s on the network; attempts 2–5 died identically without
      // touching it) and the whole 30/60/120/240s ride-out ladder is
      // spent against retries that can never succeed. Retried attempts
      // must resolve with --refresh-dependencies so the repositories
      // are re-queried once the upstream window closes (cached GOOD
      // artifacts are revalidated in place, not re-downloaded).
      final loopAt = script.indexOf('for prewarm_attempt in 1 2 3 4 5 6');
      final flagAt = script.indexOf('--refresh-dependencies');
      expect(
        flagAt,
        greaterThan(loopAt),
        reason:
            'the prewarm retries must bust Gradle\'s cached artifact-missing '
            'verdict with --refresh-dependencies — a plain re-invocation '
            'dies on the 24h "Could not find <artifact>" cache in ~1s even '
            'after the Maven Central window has closed, spending the whole '
            'ride-out budget on attempts that never touch the network '
            '(gh-2894: run 53042051019, trove4j 404-class window)',
      );
      // The bust must ride the RETRY path only: attempt 1 resolves from
      // the cache at full speed (it is also the first-touch that FILLS
      // the cache on a fresh runner); blanket --refresh-dependencies
      // would re-query every classpath artifact on the warm-runner
      // happy path for no benefit.
      final firstAttemptPlainAt = script.indexOf(
        'if [ "\$prewarm_attempt" = 1 ]; then',
      );
      final retryFlagAssignAt = script.indexOf(
        'PREWARM_FLAGS="--refresh-dependencies"',
      );
      expect(
        firstAttemptPlainAt,
        greaterThan(loopAt),
        reason:
            'the prewarm loop must branch on the attempt number so attempt 1 '
            'stays a plain resolution — the cache-bust flag must not slow '
            'the warm-runner happy path (gh-2894)',
      );
      expect(
        retryFlagAssignAt,
        greaterThan(firstAttemptPlainAt),
        reason:
            '--refresh-dependencies must be assigned on the retry branch of '
            'the attempt-1 fork — a flag outside the fork is either a '
            'no-op or a blanket bust (gh-2894)',
      );
    },
  );

  test(
    'gh-2905 AC7: the build-android ceiling fits the extended prewarm ladder',
    () {
      // The gh-2905 rework extends the ride-out to 6 attempts
      // (30+60+120+240+480s ≈ 15.5 min) against run 53074328222's
      // >8.7-min Maven Central 429 window. A ceiling that cannot carry
      // the ladder PLUS the actual APK build would turn a red window
      // into a red job-cancellation instead — the ceiling must be
      // raised in lockstep (the timeout is a ceiling, not a cost:
      // green runs are unaffected).
      final workflow = loadYaml(read('.github/workflows/ci.yml')) as YamlMap;
      final jobs = workflow['jobs'] as YamlMap;
      final job = jobs['build-android'] as YamlMap;
      final timeout = job['timeout-minutes'] as int;
      expect(
        timeout,
        greaterThanOrEqualTo(40),
        reason:
            'ci.yml build-android timeout-minutes ($timeout) cannot carry '
            'the 6-attempt prewarm ladder (≈ 15.5 min of ride-out) plus '
            'the APK build itself — a shorter ceiling cancels the job '
            'mid-ladder and re-opens the run 53074328222 red as a '
            'timeout red (gh-2905)',
      );
    },
  );
}
