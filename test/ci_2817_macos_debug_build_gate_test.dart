// gh-2817 rework — failure-triage guard for the ci.yml `build-macos`
// leg, pinned after run 50763513949 (job 156650577601, commit
// 3a8487fa) failed with:
//
//   error: the following command failed with exit code 0 but produced no
//   further output      (×2, SwiftCompile steps)
//   Command CompileXIB failed with a nonzero exit code   (no ibtool stderr)
//   ** BUILD FAILED **
//   ##[error]macOS build failed in the CocoaPods layer — likely spec drift.
//   Fix: cd flutter_app/macos && pod install --repo-update, ...
//
// That last line is the job's failure triage lying: the step grepped the
// build log for `cocoapods|pod install|pod repo|No podspec` — but the
// flutter tool echoes `Running pod install...` into EVERY build's output
// (it ran green in 9.6s in the very same log), so the broad pattern
// matches ANY build failure and misattributes a crashed ibtool to the
// CocoaPods layer. An operator following that message would regenerate
// Podfile.lock for a spec-drift failure that does not exist. The iOS
// sibling leg already does accurate triage: it probes native-assets
// signatures, then the SPECIFIC pod-drift signatures
// ("CocoaPods could not find compatible versions", "The sandbox is not in
// sync with the Podfile.lock", "No podspec found", "Error running pod
// install", "Unable to satisfy the following requirements"), and ELSE
// reports the Xcode/app layer — the layer run 50763513949 actually
// belongs to.
//
// The run is ALSO the lane's documented transient mode: the crash
// signature ("the following command failed with exit code 0 but produced
// no further output") is a build tool dying without diagnostics on the
// self-hosted mac — the same family as gh-1806's documented flake ("the
// identical SHA went green 34 minutes later ... it is the mode this lane
// already lives with"), and the same tree had built through the XIB stage
// green hours earlier (run 50735079143 reached the size gate past it).
// So the step gets ONE bounded, signature-gated re-attempt: only the
// tool-crash signature retries; genuine compile errors still fail on the
// first attempt with the accurate layer message.
//
// Static workflow-shape assert (the pattern of
// ci_macos_debug_spm_lane_guard_test.dart):
//
//   AC1  the CocoaPods layer message is gated on the SPECIFIC drift
//        signatures (the iOS leg's list) — never on the broad
//        `cocoapods|pod install|pod repo` echo that matches every failure;
//   AC2  the transient tool-crash signature triggers exactly ONE bounded
//        re-attempt, and the retry gate is that signature alone (a
//        genuine compile error never retries);
//   AC3  a failure matching neither the drift nor the crash signatures
//        reports the Xcode/app layer (the iOS leg's wording) — the layer
//        run 50763513949 was actually in.
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const workflowPath = '.github/workflows/ci.yml';
const jobName = 'build-macos';
// gh-3224 travels the step name with the leg: the build-macos leg now
// builds the release shape (`flutter build macos (release)`) so it can
// gate the real Fa.app zip (test/ci_3224_pr_real_artifact_size_gate_
// test.dart); the gh-2817 triage contract below is unchanged.
const stepName = 'flutter build macos (release)';

/// The SPECIFIC pod-drift signatures the iOS leg greps for
/// (ci.yml build-ios failure triage) — a log line must carry one of these
/// before the "CocoaPods layer / regenerate Podfile.lock" remedy fires.
/// The `Podfile\.lock` backslash is the grep -E regex escape, carried
/// verbatim from the iOS leg's run block (block scalars keep it literal).
const specificPodDriftSignatures = [
  'CocoaPods could not find compatible versions',
  'The sandbox is not in sync with the Podfile\\.lock',
  'No podspec found',
  'Error running pod install',
  'Unable to satisfy the following requirements',
];

/// The self-hosted tool-crash signature run 50763513949 died with (a
/// SwiftCompile/ibtool producing no output) — the ONLY thing allowed to
/// trigger the bounded retry.
const toolCrashSignature =
    'failed with exit code 0 but produced no further output';

String read(String path) => File(path).readAsStringSync();

YamlMap jobsOf(String workflowPath) =>
    loadYaml(read(workflowPath))['jobs'] as YamlMap;

String buildStepRun() {
  final steps = (jobsOf(workflowPath)[jobName] as YamlMap)['steps'] as YamlList;
  for (final step in steps.whereType<YamlMap>()) {
    if (step['name'] == stepName) return step['run'] as String;
  }
  fail('step "$stepName" not found in the $jobName job');
}

void main() {
  test('AC1 — the CocoaPods remedy is gated on the SPECIFIC drift '
      'signatures, not the every-failure `pod install` echo (gh-2817)', () {
    final run = buildStepRun();
    // The broad pattern matched ANY failure: the flutter tool always
    // echoes "Running pod install..." (it did, green in 9.6s, inside the
    // very failing log of run 50763513949), so a crashed ibtool was
    // misreported as "likely spec drift. Fix: pod install --repo-update".
    expect(
      run.contains("grep -qiE 'cocoapods|pod install|pod repo|No podspec'"),
      isFalse,
      reason:
          'the build-macos triage still greps the broad '
          '`cocoapods|pod install|pod repo|No podspec` pattern — it '
          'matches the flutter tool\'s own "Running pod install..." echo '
          'on EVERY failure, so the ::error misattributes any non-pod '
          'crash to the CocoaPods layer (run 50763513949: a CompileXIB '
          'tool crash reported as "likely spec drift. Fix: pod install '
          '--repo-update"). Use the iOS leg\'s specific drift signatures',
    );
    for (final signature in specificPodDriftSignatures) {
      expect(
        run.contains(signature),
        isTrue,
        reason:
            'the build-macos triage must probe the specific pod-drift '
            'signature "$signature" (the iOS leg\'s list) before firing '
            'the CocoaPods remedy — a drift class the pods-cache epoch '
            'actually produces deserves its named fix, everything else '
            'must NOT be told to regenerate Podfile.lock',
      );
    }
    expect(
      run.contains("pod install --repo-update"),
      isTrue,
      reason: 'the genuine-drift remedy keeps its named fix',
    );
  });

  test('AC2 — the transient tool-crash signature retries exactly once, '
      'and nothing else retries (gh-2817)', () {
    final run = buildStepRun();
    expect(
      run.contains(toolCrashSignature),
      isTrue,
      reason:
          'run 50763513949 failed with the tool-crash signature '
          '"the following command failed with exit code 0 but produced '
          'no further output" (×2 SwiftCompile + CompileXIB with no '
          'ibtool stderr) — the self-hosted lane\'s documented transient '
          'mode (gh-1806: the identical SHA went green 34 minutes later, '
          '"the mode this lane already lives with"), and the same tree '
          'had built through the XIB stage green hours earlier '
          '(run 50735079143 reached the size gate). The step must '
          're-attempt the build once on exactly that signature',
    );
    // Exactly ONE retry: the crash signature is probed once as the retry
    // gate (attempt 1 → retry; attempt 2 → fall through to triage), and
    // the probe is the ONLY continue path.
    final retryProbes = RegExp.escape(
      toolCrashSignature,
    ).allMatches(run).length;
    expect(
      retryProbes,
      1,
      reason:
          'the crash signature must appear exactly once — as the single '
          'bounded retry gate. More probes mean unbounded or multi-shot '
          'retries on a ~17-minute build',
    );
    expect(
      run.contains('continue'),
      isTrue,
      reason:
          'the retry rides the loop via continue (bounded by the '
          'attempt counter)',
    );
  });

  test('AC3 — a failure matching neither drift nor crash signatures '
      'reports the Xcode/app layer (gh-2817)', () {
    final run = buildStepRun();
    expect(
      run.contains('Xcode/app layer'),
      isTrue,
      reason:
          'run 50763513949 belonged to the Xcode/app layer (CompileXIB, '
          'no pod signature anywhere) and the triage had no answer for '
          'that layer — the operator got a CocoaPods remedy for a '
          'non-CocoaPods failure. Mirror the iOS leg: no drift signature '
          'and no crash signature → name the Xcode/app layer and point '
          'at the first error in the raw log',
    );
  });
}
