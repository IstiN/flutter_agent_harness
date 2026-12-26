// gh-2833 — the daily-publish testflight leg (build-mobile.yml `build-ios`,
// "Build iOS IPA") red'd on run 51902545883 (2026-12-26) at the
// "Upload IPA Artifact" step with `##[error]Upload progress stalled.` while
// every earlier step of the job was green: the self-hosted macos-m5 box's
// blob-storage uplink degraded to ~27 KB/s, zero 8 MB chunks completed
// within the 5-minute window upload-artifact's internal progress monitor
// allows, the action aborted — and the SAME attempt then pushed the
// remaining ~59 MB through over the next 14 minutes. The step was a
// single-shot, unretryable one-shot upload: pure network roulette, zero
// code faults — the same class the repo already cured elsewhere
// (gh-1412 "one transient blob-storage reset reds a green leg",
// gh-2736/gh-1310 "one unretryable download reds the leg" → bounded retry
// OUTSIDE the unretryable path), but the IPA upload never got the valve.
//
// The cure is the gh-1412 one-shot retry shape plus the one property that
// makes it actually rescue the JOB (verified empirically on a probe run:
// a failed primary without continue-on-error reds the job even when a
// later retry and every following step succeed):
//  AC1  the primary IPA upload carries an `id` (the retry keys on
//       steps.<id>.outcome), `continue-on-error: true` (a transient
//       primary failure must not red the leg by itself — only a failed
//       RETRY may) and `overwrite: true` (gh-2200 rerun idempotency: a
//       rerun --failed never fires the retry — the first attempt's upload
//       succeeded — so the primary must REPLACE the previous attempt's
//       same-named artifact, never stack a duplicate beside it),
//  AC2  the primary is followed immediately by a retry step on the SAME
//       digest-pinned action (gh-995 line), keyed on
//       `steps.<id>.outcome == 'failure'`, with the SAME artifact
//       name/path/retention-days and `overwrite: true` — a stalled
//       attempt can leave the artifact record half-registered; without
//       overwrite the retry would die on "already exists" and guard
//       nothing,
//  AC3  the retry carries NO `continue-on-error`: two consecutive upload
//       failures still red the leg loudly — the testflight verdict stays
//       honest when the uplink is genuinely down,
//  AC4  the retry is keyed on the primary's outcome alone (no `always()`
//       evidence contract here — unlike the ci.yml evidence uploads this
//       upload runs only on the leg's green path, so the retry must not
//       widen its firing window beyond "the primary actually failed").
//
// Deliberately YAML-level asserts (the ci_pty_artifact_upload_retry_guard_
// test.dart / ci_android_gradle_retry_guard_test.dart static pattern — a
// future refactor that drops the retry must red here, not silently
// re-enter the roulette).
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

const mobileWorkflowPath = '.github/workflows/build-mobile.yml';
const iosJobId = 'build-ios';

/// The digest pin every upload-artifact step (retry included) must carry —
/// the same line test/release_hygiene_test.dart pins repo-wide (gh-995).
const artifactPin =
    'actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9';

bool isUploadStep(YamlMap step) =>
    (step['uses']?.toString() ?? '').startsWith('actions/upload-artifact@');

bool uploadsIpa(YamlMap step) =>
    isUploadStep(step) &&
    (step['with'] as YamlMap?)?['name']?.toString() == 'ios-ipa';

List<YamlMap> jobSteps(String jobId) {
  final root = loadYaml(read(mobileWorkflowPath)) as YamlMap;
  final jobs = root['jobs'] as YamlMap;
  final job = jobs[jobId];
  if (job is! YamlMap) {
    throw StateError('job $jobId missing from $mobileWorkflowPath');
  }
  return (job['steps'] as YamlList).whereType<YamlMap>().toList();
}

void main() {
  group('gh-2833 — build-ios IPA upload rides a one-shot retry', () {
    final steps = jobSteps(iosJobId);
    final primaries = [
      for (final step in steps)
        if (uploadsIpa(step) &&
            !(step['if']?.toString() ?? '').contains("outcome == 'failure'"))
          step,
    ];
    final retries = [
      for (final step in steps)
        if (uploadsIpa(step) &&
            (step['if']?.toString() ?? '').contains("outcome == 'failure'"))
          step,
    ];

    test('the job carries exactly one primary IPA upload and its retry', () {
      expect(
        primaries,
        hasLength(1),
        reason:
            '"Build iOS IPA" must have exactly ONE primary ios-ipa upload '
            '(the Upload IPA Artifact step) — a second one would stack '
            'duplicates or signal the upload moved out of this map',
      );
      expect(
        retries,
        hasLength(1),
        reason:
            'the primary IPA upload lost its gh-2833 retry step — the '
            'leg is back on the one-stall-reds-the-day roulette '
            '(run 51902545883)',
      );
    });

    test(
      'AC1: the primary upload carries id + continue-on-error + overwrite',
      () {
        final primary = primaries.single;
        expect(
          primary['id'],
          'upload_ios_ipa',
          reason:
              'the primary upload step "Upload IPA Artifact" lost its id '
              '— the gh-2833 retry keys on steps.upload_ios_ipa.outcome',
        );
        expect(
          primary['continue-on-error'],
          true,
          reason:
              'the primary IPA upload must be continue-on-error: GitHub '
              'marks the JOB failed when any step without '
              'continue-on-error fails even if later steps succeed — '
              'without it a transient stall reds the leg even when the '
              'retry lands the artifact (probe-verified semantics)',
        );
        expect(
          (primary['with'] as YamlMap)['overwrite'],
          true,
          reason:
              'primary upload must overwrite: on a rerun --failed the '
              'gh-2833 retry never fires (the first attempt succeeded), '
              'so overwrite:false uploads a second same-named ios-ipa '
              'artifact and download-artifact resolves the STALE one '
              '(gh-2200 lesson)',
        );
        expect(
          primary['uses'],
          artifactPin,
          reason:
              'the primary upload must stay on the current digest-pinned '
              'upload-artifact line (gh-995, release_hygiene_test.dart)',
        );
      },
    );

    test('AC2: the retry re-uploads the SAME artifact, overwrite:true', () {
      final primary = primaries.single;
      final retry = retries.single;
      expect(
        retry['uses'],
        artifactPin,
        reason:
            'the retry must ride the same digest-pinned upload-artifact '
            'line (gh-995 pin)',
      );
      expect(
        retry['if']?.toString(),
        contains("steps.upload_ios_ipa.outcome == 'failure'"),
        reason: 'the retry must fire only on the failed primary upload',
      );
      expect(
        (retry['with'] as YamlMap)['overwrite'],
        true,
        reason:
            'the retry must overwrite the half-registered artifact a '
            'stall-class failure leaves behind — with the default '
            'overwrite:false the retry dies on "already exists"',
      );
      expect(
        (retry['with'] as YamlMap)['name'],
        (primary['with'] as YamlMap)['name'],
        reason:
            'the retry must re-upload the SAME ios-ipa artifact name '
            'submit-ios and the release job download',
      );
      expect(
        (retry['with'] as YamlMap)['path'],
        (primary['with'] as YamlMap)['path'],
        reason:
            'the retry must re-upload the SAME path the TestFlight submit '
            'consumes — a drifted path would upload wrong/empty content '
            'under the correct artifact name',
      );
      expect(
        (retry['with'] as YamlMap)['retention-days'],
        (primary['with'] as YamlMap)['retention-days'],
        reason:
            'the retry must keep the SAME retention-days — a re-upload '
            'that outlives (or dies before) the window its consumers '
            'expect silently shifts the artifact contract',
      );
    });

    test(
      'AC3: the retry is NOT continue-on-error (double failure reds loudly)',
      () {
        final retry = retries.single;
        expect(
          retry['continue-on-error'],
          isNot(true),
          reason:
              'a genuinely dead uplink must still fail the leg loudly — '
              'two consecutive upload failures are a real outage, not '
              'roulette',
        );
      },
    );

    test('AC4: the retry fires on the primary outcome alone', () {
      final retry = retries.single;
      expect(
        retry['if']?.toString(),
        isNot(contains('always()')),
        reason:
            'this upload has no always() evidence contract (unlike the '
            'ci.yml evidence uploads it runs only on the green path) — '
            'the retry must not widen its firing window beyond "the '
            'primary actually failed"',
      );
    });
  });
}
