// gh-2817 PR CI — the `flutter-tests` shard materializes the LFS-tracked
// fastlane PNGs before running.
//
// Run 50754530098 red'd `Flutter app tests (shard 0/2)` on this PR with 2
// failures, both PNG-decode: android_icon_test's `Play store listing icon =
// iOS master at 512, mirrored to ru-RU` ("could not decode
// flutter_app/fastlane/metadata/android/en-US/images/icon.png") and
// play_store_listing_guard's `every images/ file matches its Play asset-class
// spec` (19 × "not a decodable PNG/JPEG").
//
// Root cause: commit 3f775c8e (in main) moved the store-listing screenshots
// into Git LFS (.gitattributes: `flutter_app/fastlane/**/*.png filter=lfs`),
// so a plain actions/checkout leaves 130-byte LFS pointer text files where
// the guards expect pixels. Every other leg that consumes LFS bytes
// materializes them through ./.github/actions/materialize-goldens (ci.yml
// golden-regen, omp-mock shards, store-metadata, site-mobile); the
// flutter-tests job was the only LFS consumer left unmaterialized.
//
// Deliberately YAML-level asserts (the ci_core_shard_timeout_guard_test.dart
// static pattern):
//  AC1  the `flutter-tests` job calls ./.github/actions/materialize-goldens;
//  AC2  its include covers the fastlane LFS path spec from .gitattributes
//       (flutter_app/fastlane/**) — the only non-golden LFS tree the
//       non-golden flutter_app suite reads;
//  AC3  the materialize step runs BEFORE the `flutter test` step — a
//       materialization after the run defends nothing;
//  AC4  the .gitattributes LFS spec still carries the fastlane pattern —
//       dropping the LFS tracking (or renaming the tree) must re-red this
//       guard so the include is updated with it.
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

const ci = '.github/workflows/ci.yml';
const gitattributes = '.gitattributes';
const jobId = 'flutter-tests';

/// The LFS path spec the failing guards decode (android_icon_test.dart
/// and play_store_listing_guard_test.dart both walk
/// flutter_app/fastlane/metadata/android/**/images/*.png).
const fastlaneLfsPattern = 'flutter_app/fastlane/**';

YamlMap job(String id) {
  final root = loadYaml(read(ci)) as YamlMap;
  final jobs = root['jobs'] as YamlMap;
  final job = jobs[id];
  if (job is! YamlMap) throw StateError('job $id missing from $ci');
  return job;
}

List<YamlMap> jobSteps(String id) =>
    (job(id)['steps'] as YamlList).whereType<YamlMap>().toList();

bool isMaterializeStep(YamlMap step) =>
    (step['uses']?.toString() ?? '') ==
    './.github/actions/materialize-goldens';

bool isFlutterTestStep(YamlMap step) =>
    (step['run']?.toString() ?? '').contains('flutter test');

void main() {
  group('gh-2817 — flutter-tests shard materializes fastlane LFS PNGs', () {
    final steps = jobSteps(jobId);
    final materialize = [
      for (final s in steps)
        if (isMaterializeStep(s)) s,
    ];
    final flutterTest = [
      for (final s in steps)
        if (isFlutterTestStep(s)) s,
    ];

    test('AC1: the job calls materialize-goldens', () {
      expect(
        materialize,
        hasLength(1),
        reason:
            'flutter_app/fastlane/**/*.png is LFS-tracked (.gitattributes), '
            'so a plain checkout leaves pointer files where '
            'android_icon_test and play_store_listing_guard decode pixels — '
            'run 50754530098 red exactly there. Every other LFS-consuming '
            'leg already materializes through this composite action.',
      );
    });

    test('AC2: the include covers the fastlane LFS path spec', () {
      final include =
          (materialize.single['with'] as YamlMap?)?['include']?.toString();
      expect(
        include,
        fastlaneLfsPattern,
        reason:
            'the two failing guards decode only the fastlane metadata PNGs '
            '— pull exactly that tree, matching the targeted include style '
            'of the sibling legs (flutter_app/test/goldens/**, '
            'test/integration/screenshots/omp_ref/**)',
      );
    });

    test('AC3: materialization precedes the flutter test step', () {
      expect(
        flutterTest,
        hasLength(1),
        reason: 'exactly one flutter test invocation in the shard',
      );
      expect(
        steps.indexOf(materialize.single),
        lessThan(steps.indexOf(flutterTest.single)),
        reason:
            'a materialize step after flutter test defends nothing — the '
            'guards decode at test time',
      );
    });

    test('AC4: .gitattributes still LFS-tracks the fastlane tree', () {
      final spec = read(gitattributes);
      expect(
        spec,
        contains('$fastlaneLfsPattern/*.png filter=lfs'),
        reason:
            'the guard pins the pairing: while the PNGs are LFS-tracked the '
            'shard must materialize them; if the LFS tracking moves or '
            'drops, update fastlaneLfsPattern together with .gitattributes',
      );
    });
  });
}
