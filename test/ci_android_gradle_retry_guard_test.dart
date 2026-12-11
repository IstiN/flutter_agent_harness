// gh-2736 — the daily-publish `play` leg (build-mobile.yml) red'd on
// 2026-12-11 at the "Build Android APK (store)" job: a transient HTTP 429
// (Too Many Requests) from repo.maven.apache.org hit a mid-build Gradle
// download (the KGP 2.3.20 plugin marker the build resolves because
// `android.builtInKotlin=false` + four pub plugins still apply their own
// KGP), Gradle treated the 4xx as fatal and DISABLED the mavenCentral
// repository for the rest of the build, and the next resolution —
// io.flutter:flutter_embedding_release for
// `:app_links:releaseCompileClasspath` — failed, killing
// `:app_links:compileReleaseJavaWithJavac`. The flutter tool's built-in
// retry re-runs 100ms later — inside the same rate-limit window — and
// fails in ~2s; Gradle's own internal transient-retry rides out only
// ~3s (3 attempts, 1s→2s backoff). The AAB and god-APK siblings built
// green on the same tree minutes later: pure network roulette, zero code
// faults — and BOTH Gradle-driving steps of the leg (the AAB lane and
// the flavor-APK matrix) ran the roulette BARE.
//
// The cure is the repo's established valve for this exact class
// (gh-1655/gh-1757/gh-2072: "one unretryable mid-build download reds the
// leg" → bounded retry OUTSIDE the unretryable path; #726/gh-1310: ONE
// shared composite action + a static guard so the pattern can't stay
// trapped in one step): `.github/actions/android-gradle-build-retry`
// runs a Gradle-driving build with a bounded 3-attempt / 60s+120s
// backoff loop (≈3 min of ride-out across a rate-limit window,
// trivially inside the 45m job ceilings) and fails LOUDLY when the
// budget is spent.
//
// Deliberately YAML-level asserts (the ci_pub_get_retry_guard_test.dart /
// ci_android_release_jdk_guard_test.dart static pattern — a future bare
// Gradle build step must red here, not silently re-enter the roulette):
//  AC1  the shared action exists, is composite, receives the build
//       command through a QUOTE-SAFE env var (inline template expansion
//       would break on the command's own double quotes), runs it through
//       a bounded `for attempt in 1 2 3` loop with 60s+120s backoff, and
//       fails loudly (::error:: + non-zero exit) after the budget,
//  AC2  BOTH Gradle-driving build jobs of build-mobile.yml
//       (build-android AAB lane, build-android-apks flavor matrix) run
//       their build through the shared action, and NO run-step in those
//       jobs invokes a Gradle-driving command bare anymore,
//  AC3  each Gradle-driving job wires the action exactly once (a count
//       below means a build step lost the retry in a refactor; above
//       means a new build site appeared that this map must
//       acknowledge).
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

const actionPath = '.github/actions/android-gradle-build-retry/action.yml';
const actionUses = './.github/actions/android-gradle-build-retry';
const mobileWorkflowPath = '.github/workflows/build-mobile.yml';

/// The Gradle-driving commands a `run:` step may no longer carry bare in
/// the leg's build jobs (gh-2736: exactly these invocations ran the
/// Maven Central download roulette unretryable).
bool drivesGradleBuild(String text) =>
    text.contains('flutter build apk') ||
    text.contains('flutter build appbundle') ||
    text.contains('fastlane android build_release');

/// build-mobile.yml job → the build command its Gradle-driving step must
/// route through the shared retry action. `build-android` builds the
/// store AAB through the fastlane lane; `build-android-apks` builds both
/// flavor APKs through one FLAVOR-driven step. The emulator-IT job is
/// disabled (`if: false`) and installs a prebuilt APK — no Gradle.
const gradleDrivingJobs = <String, String>{
  'build-android': 'fastlane android build_release',
  'build-android-apks': 'flutter build apk',
};

YamlList? stepsOf(YamlMap job) => job['steps'] as YamlList?;

void main() {
  test(
    'gh-2736 AC1: the shared gradle-build-retry action exists and is bounded',
    () {
      final actionText = read(actionPath);
      final action = loadYaml(actionText) as YamlMap;
      expect(
        action['runs'],
        isA<YamlMap>(),
        reason:
            '$actionPath must be a composite action (runs: using: composite)',
      );
      expect(
        (action['runs'] as YamlMap)['using'],
        'composite',
        reason: '$actionPath must be composite — the two build steps share it',
      );
      final inputs = action['inputs'] as YamlMap?;
      expect(
        inputs?.keys,
        contains('command'),
        reason: '$actionPath must take the build command as an input',
      );

      // The retry loop: bounded, with real backoff. gh-2736's failure is a
      // rate-limit window — the flutter tool's own retry (100ms) and
      // Gradle's internal budget (~3s) both give up inside it, so the
      // waits here must be minutes-scale, not milliseconds-scale.
      final script = (action['runs'] as YamlMap)['steps'] as YamlList;
      final runSteps = script
          .map((s) => s as YamlMap)
          .where((s) => s['run'] is String)
          .map((s) => s['run'] as String)
          .toList();
      expect(runSteps, isNotEmpty, reason: '$actionPath needs a run step');
      final retryScript = runSteps.join('\n');
      expect(
        retryScript,
        contains('for attempt in 1 2 3'),
        reason:
            'the retry must be BOUNDED (3 attempts) — an unbounded or '
            'single-shot loop re-opens the gh-2736 roulette',
      );
      expect(
        retryScript,
        contains('sleep 60'),
        reason: 'first backoff must be 60s',
      );
      expect(
        retryScript,
        contains('sleep 120'),
        reason: 'second backoff must be 120s',
      );
      expect(
        retryScript,
        contains('::error::'),
        reason:
            'the budget-exhausted failure must be LOUD (::error:: '
            'annotation), never a silent drop to a bare failure',
      );
      expect(
        retryScript,
        contains('bash -ec "\$BUILD_COMMAND"'),
        reason:
            'the command must be executed from a QUOTE-SAFE env var — '
            'an inline \${{ inputs.command }} template expansion breaks on '
            "the command's own double quotes (flavor dart-define etc.)",
      );
      expect(
        actionText,
        contains('BUILD_COMMAND: \${{ inputs.command }}'),
        reason:
            'the env var carrying the build command must be wired from '
            'the command input (quote-safe transport — inline template '
            'expansion of the command breaks on its own double quotes)',
      );
    },
  );

  test(
    'gh-2736 AC2/AC3: build-mobile.yml gradle builds ride the retry action',
    () {
      final root = loadYaml(read(mobileWorkflowPath)) as YamlMap;
      final jobs = root['jobs'] as YamlMap;
      var totalUses = 0;
      gradleDrivingJobs.forEach((jobKey, expectedCommand) {
        final job = jobs[jobKey] as YamlMap?;
        expect(
          job,
          isNotNull,
          reason:
              '$mobileWorkflowPath lost the `$jobKey` job — update '
              'gradleDrivingJobs with the rename',
        );
        final steps = stepsOf(job!)!;
        final uses = <YamlMap>[];
        for (final step in steps) {
          final map = step as YamlMap;
          final usesValue = map['uses'];
          if (usesValue is String && usesValue.startsWith(actionUses)) {
            uses.add(map);
            continue;
          }
          final run = map['run'];
          if (run is String && drivesGradleBuild(run)) {
            fail(
              '$mobileWorkflowPath:$jobKey has a BARE Gradle-driving '
              'run-step (${map['name']}) — it re-enters the gh-2736 '
              'Maven Central download roulette (one 429 reds the leg '
              'with no retry). Route it through $actionUses with '
              '`command:` instead.',
            );
          }
        }
        expect(
          uses,
          hasLength(1),
          reason:
              '$mobileWorkflowPath:$jobKey must wire the shared retry '
              'action exactly once — a count below means a build step '
              'lost the retry in a refactor; above means a new build '
              'site appeared that gradleDrivingJobs must acknowledge',
        );
        final with_ = uses.single['with'];
        expect(
          with_,
          isA<YamlMap>(),
          reason:
              '$mobileWorkflowPath:$jobKey uses $actionUses without '
              '`with: command:`',
        );
        final command = (with_ as YamlMap)['command'];
        expect(
          command,
          isA<String>(),
          reason:
              '$mobileWorkflowPath:$jobKey passes no build command to '
              '$actionUses',
        );
        expect(
          (command as String),
          contains(expectedCommand),
          reason:
              '$mobileWorkflowPath:$jobKey routes an unexpected command '
              'through $actionUses (expected it to contain '
              '`$expectedCommand`) — update gradleDrivingJobs TOGETHER '
              'with the build command change',
        );
        totalUses += uses.length;
      });
      expect(totalUses, gradleDrivingJobs.length);
    },
  );
}
