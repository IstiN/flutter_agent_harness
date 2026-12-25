// gh-2829 — the macOS golden jobs must materialize EVERY LFS tree their
// goldens read, and the golden-regen commit-back must not silently drop
// re-captured store-listing baselines.
//
// HISTORY: run 51768359658 (2026-12-25, head 29535dde) — "Golden suite
// (macOS baselines)" failed 12 tests in two classes:
//
//   1. "Invalid image data" ×7 — the five `play store_*` frames of
//      store_screenshots_test.dart and both `play_store_assets_test.dart`
//      feature graphics decode their baselines from
//      flutter_app/fastlane/metadata/android/**. Those PNGs live in Git
//      LFS since 3f75c8e2c (2026-12-20), but every macOS golden job
//      materialized ONLY flutter_app/test/goldens/** — the checkout
//      leaves the fastlane paths as pointer TEXT, and decoding a pointer
//      as PNG throws exactly that exception. 390 tests passed, so LFS
//      itself is healthy on the runner; the include list is the defect.
//      The same narrow include guards nightly.yml's build-release macOS
//      golden row — the identical red waits for its next run.
//
//   2. Stale App Store baselines ×5 — `Pixel test failed, 19.93%` on
//      store/en/ios/*.png. The capture half of golden-regen DOES
//      re-capture those frames (`--update-goldens` writes every golden
//      the tests render, and the artifact upload lists
//      flutter_app/test/goldens/store/ + the fastlane listing trees),
//      but the commit-back step named "Install only the macOS golden
//      baselines" installs ONLY flutter_app/test/goldens/goldens — so
//      every regen dropped the store re-captures on the floor
//      (dd28cb8040: 86 committed files, zero under store/ or fastlane/).
//      The repair path cannot heal drift it silently un-installs.
//
//   AC1  ci.yml flutter-app-goldens, golden-regen.yml regen, and
//        nightly.yml build-release materialize BOTH LFS roots the
//        macOS goldens read: flutter_app/test/goldens/** AND
//        flutter_app/fastlane/**.
//   AC2  The golden-regen artifact keeps carrying every re-captured
//        tree (goldens/, store/, fastlane listing assets) — the
//        commit-back's contract is meaningless otherwise.
//   AC3  The commit-back install applies store/ and the fastlane
//        listing trees with the same rooted-layout tolerance as
//        goldens/, its raw-PNG-blob check covers the fastlane staged
//        paths too, and its byte-identical detection spans every
//        installed tree (a store-only re-capture must still commit).
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const ci = '.github/workflows/ci.yml';
const goldenRegen = '.github/workflows/golden-regen.yml';
const nightly = '.github/workflows/nightly.yml';

const unitGoldens = 'flutter_app/test/goldens/**';
const storeListings = 'flutter_app/fastlane/**';

String read(String path) => File(path).readAsStringSync();
YamlMap jobsOf(String workflowPath) =>
    loadYaml(read(workflowPath))['jobs'] as YamlMap;

/// Every materialize-goldens step of [job] as (uses, with) maps.
List<YamlMap> materializeSteps(YamlMap job) => (job['steps'] as YamlList)
    .map((s) => s as YamlMap)
    .where(
      (s) => s['uses']?.toString().contains('materialize-goldens') ?? false,
    )
    .toList();

/// `with.path` (multi-line glob list) of the step whose name contains
/// [needle] — the artifact manifest of an upload-artifact step.
String uploadPathList(YamlMap job, String needle) {
  final step = (job['steps'] as YamlList)
      .map((s) => s as YamlMap)
      .firstWhere((s) => s['name']?.toString().contains(needle) ?? false);
  return (step['with'] as YamlMap)['path']?.toString() ?? '';
}

/// Comment-stripped `run` body of the step whose name contains [needle].
String stepRunScript(YamlMap job, String needle) {
  return stepRawRun(job, needle)
      .split('\n')
      .map((line) {
        final hash = line.indexOf('#');
        return hash == -1 ? line : line.substring(0, hash);
      })
      .join('\n');
}

/// Verbatim `run` body of the step whose name contains [needle].
String stepRawRun(YamlMap job, String needle) {
  final step = (job['steps'] as YamlList)
      .map((s) => s as YamlMap)
      .firstWhere((s) => s['name']?.toString().contains(needle) ?? false);
  return step['run']?.toString() ?? '';
}

void expectMaterializesBothRoots(String workflow, String jobId) {
  final job = jobsOf(workflow)[jobId] as YamlMap;
  final steps = materializeSteps(job);
  expect(
    steps,
    isNotEmpty,
    reason:
        '$workflow:$jobId lost its materialize-goldens step — without '
        'LFS smudge every golden on a self-hosted runner is pointer text',
  );
  for (final step in steps) {
    final include = (step['with'] as YamlMap?)?['include']?.toString() ?? '';
    expect(
      include.contains(unitGoldens),
      isTrue,
      reason:
          '$workflow:$jobId materialize include "$include" no longer '
          'pulls the unit-test goldens ($unitGoldens)',
    );
    expect(
      include.contains(storeListings),
      isTrue,
      reason:
          '$workflow:$jobId materialize include "$include" does not pull '
          "the committed Play listing assets ($storeListings) — the play "
          'store_* frames and the feature graphics decode LFS pointer '
          'text as PNG and fail with "Invalid image data" (gh-2829, run '
          '51768359658)',
    );
  }
}

void main() {
  group('AC1 — macOS golden jobs materialize both LFS golden roots', () {
    test('ci.yml flutter-app-goldens (informational drift signal)', () {
      expectMaterializesBothRoots(ci, 'flutter-app-goldens');
    });

    test('golden-regen.yml regen (authoritative verify + capture)', () {
      expectMaterializesBothRoots(goldenRegen, 'regen');
    });

    test('nightly.yml build-release (nightly golden guard row)', () {
      expectMaterializesBothRoots(nightly, 'build-release');
    });
  });

  group('AC2 — the re-capture artifact keeps carrying every baseline tree', () {
    final regen = jobsOf(goldenRegen)['regen'] as YamlMap;
    final uploadScript = uploadPathList(regen, 'Upload re-captured goldens');

    test('the artifact lists test/goldens/goldens and test/goldens/store', () {
      expect(uploadScript.contains('test/goldens/goldens/'), isTrue);
      expect(uploadScript.contains('test/goldens/store/'), isTrue);
    });

    test('the artifact lists the fastlane Play listing assets', () {
      for (final tree in <String>[
        'fastlane/metadata/android/en-US/images/phoneScreenshots/',
        'fastlane/metadata/android/en-US/images/tenInchScreenshots/',
        'fastlane/metadata/android/ru-RU/images/phoneScreenshots/',
        'fastlane/metadata/android/en-US/images/featureGraphic.png',
        'fastlane/metadata/android/ru-RU/images/featureGraphic.png',
      ]) {
        expect(
          uploadScript.contains(tree),
          isTrue,
          reason:
              're-capture artifact no longer carries $tree — the '
              'commit-back cannot install what the artifact dropped',
        );
      }
    });
  });

  group('AC3 — the commit-back installs and guards every re-captured tree', () {
    final commitJob = jobsOf(goldenRegen)['commit-baselines'] as YamlMap;
    final installScript = stepRunScript(commitJob, 'Install');

    test(
      'install covers the App Store listing frames (test/goldens/store)',
      () {
        expect(
          installScript.contains("install_tree 'test/goldens/store'"),
          isTrue,
          reason:
              'the commit-back installs ONLY test/goldens/goldens — every '
              'regen dropped the re-captured store/en|ru/{ios,ipad,mac} '
              'frames, leaving the 19.93% drift unhealable (dd28cb8040: 86 '
              'files, zero under store/)',
        );
      },
    );

    test('install covers the fastlane Play listing assets', () {
      for (final tree in <String>[
        "install_tree 'fastlane/metadata/android/en-US/images/phoneScreenshots'",
        "install_tree 'fastlane/metadata/android/en-US/images/tenInchScreenshots'",
        "install_tree 'fastlane/metadata/android/ru-RU/images/phoneScreenshots'",
        "install_tree 'fastlane/metadata/android/en-US/images/featureGraphic.png'",
        "install_tree 'fastlane/metadata/android/ru-RU/images/featureGraphic.png'",
      ]) {
        expect(
          installScript.contains(tree),
          isTrue,
          reason:
              'commit-back install is missing `$tree` — the play listing '
              're-captures are dropped every regen and the play frames '
              'never converge (gh-2829)',
        );
      }
    });

    test('the raw-PNG-blob check spans the fastlane staged paths too', () {
      expect(
        installScript.contains("'flutter_app/test/goldens/**/*.png'"),
        isTrue,
        reason: 'the staged-pointer check lost the unit-test golden pathspec',
      );
      expect(
        installScript.contains("'flutter_app/fastlane/**/*.png'"),
        isTrue,
        reason:
            'the staged-pointer check covers only test/goldens — a raw '
            'PNG blob staged under flutter_app/fastlane would sail into '
            'the commit and bloat the factory checkout',
      );
    });

    test('byte-identical detection spans every installed tree', () {
      expect(
        installScript.contains('mkdir -p "\$(dirname "\$tree_dest")"'),
        isTrue,
        reason:
            'a FILE tree (featureGraphic.png) must mkdir its PARENT only — '
            'mkdir on the dest path itself creates a directory named '
            '*.png and cp nests the asset inside it (the sandbox run '
            'catches this; the shape pin keeps it from regressing)',
      );
      final quiet = installScript
          .split('\n')
          .firstWhere((l) => l.contains('git diff --cached --quiet'));
      expect(
        quiet.contains('flutter_app/test/goldens'),
        isTrue,
        reason: 'the changed-detection quiet diff lost the golden trees',
      );
      expect(
        quiet.contains('flutter_app/fastlane'),
        isTrue,
        reason:
            'changed-detection diffs only the unit-test goldens — a '
            'store/fastlane-only re-capture would report "byte-identical" '
            'and commit nothing, re-opening the silent-green shape AC2 of '
            'gh-2642 forbids',
      );
    });
  });

  group('AC4 — the install step behaves (sandbox run of the extracted script)', () {
    // The YAML-level shape pins above cannot prove the step RUNS: the
    // mkdir/cp/add plumbing is where the silent drop lived, and a
    // wholesale `mkdir -p` on a FILE destination dies under `set -e` (the
    // featureGraphic.png trees). Extract the install step verbatim from
    // golden-regen.yml and execute it against a sandbox git repo + a
    // flutter_app-rooted artifact — the layout upload-artifact actually
    // produces for the multi-path upload.
    const presentTrees = [
      'test/goldens/store/en/ios/store_apps.png',
      'test/goldens/store/ru/mac/store_media.png',
      'fastlane/metadata/android/en-US/images/phoneScreenshots/02_store_apps.png',
      'fastlane/metadata/android/ru-RU/images/featureGraphic.png',
    ];
    const absentTrees = [
      'test/goldens/store/en/phone/store_apps.png',
      'fastlane/metadata/android/en-US/images/tenInchScreenshots/03_store_inapp.png',
      'fastlane/metadata/android/ru-RU/images/tenInchScreenshots/04_store_media.png',
      'fastlane/metadata/android/en-US/images/featureGraphic.png',
    ];

    /// One canonical LFS pointer blob (the strict check passes offline).
    String pointer() =>
        'version https://git-lfs.github.com/spec/v1\n'
        'oid sha256:e3b0c44298fc1c149afbf4c8996fb924'
        '27ae41e4649b934ca495991b7852b855\n'
        'size 7\n';

    void runGit(
      String repoPath,
      String home,
      List<String> args, {
      required bool mustPass,
    }) {
      final r = Process.runSync(
        'git',
        args,
        workingDirectory: repoPath,
        environment: {'HOME': home, 'PATH': Platform.environment['PATH']!},
      );
      if (mustPass && r.exitCode != 0) {
        fail('git ${args.first} failed: ${r.stderr}');
      }
    }

    ({int exitCode, String out, String err, String ghOut, String repoPath})
    runInstall({String rawBlobAt = '', bool seedRepoWithPointers = false}) {
      final tmp = Directory.systemTemp.createTempSync('golden_install_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final repoPath = '${tmp.path}/repo';
      Directory(repoPath).createSync(recursive: true);
      runGit(repoPath, tmp.path, ['init', '-q'], mustPass: true);
      runGit(repoPath, tmp.path, [
        'config',
        'user.email',
        'guard@test',
      ], mustPass: true);
      runGit(repoPath, tmp.path, [
        'config',
        'user.name',
        'guard',
      ], mustPass: true);
      // Pre-existing repo state the skip path must leave untouched.
      File(
        '$repoPath/flutter_app/test/goldens/goldens/.keep',
      ).createSync(recursive: true);
      File(
          '$repoPath/flutter_app/fastlane/metadata/android/en-US/images/icon.png',
        )
        ..createSync(recursive: true)
        ..writeAsStringSync('repo-icon-untouched\n');
      if (seedRepoWithPointers) {
        // Settled state: the repo already carries exactly the bytes the
        // artifact would install, so the install must report no change.
        for (final rel in presentTrees) {
          File('$repoPath/flutter_app/$rel')
            ..createSync(recursive: true)
            ..writeAsStringSync(pointer());
        }
      }
      runGit(repoPath, tmp.path, ['add', '-A'], mustPass: true);
      runGit(repoPath, tmp.path, ['commit', '-qm', 'base'], mustPass: true);
      final head = Process.runSync(
        'git',
        ['rev-parse', 'HEAD'],
        workingDirectory: repoPath,
        environment: {'HOME': tmp.path, 'PATH': Platform.environment['PATH']!},
      ).stdout.toString().trim();

      // The artifact, flutter_app-rooted — multi-path upload-artifact's
      // common-ancestor layout. goldens/ must exist (`test -d` below).
      final art = '${tmp.path}/artifact';
      // The artifact mirrors the repo state it was captured from: the
      // goldens/ tree carries its .keep, so a settled install must not
      // stage a deletion of it.
      File(
        '$art/flutter_app/test/goldens/goldens/.keep',
      ).createSync(recursive: true);
      for (final rel in presentTrees) {
        File('$art/flutter_app/$rel')
          ..createSync(recursive: true)
          ..writeAsStringSync(
            rel == rawBlobAt ? '\x89PNG raw blob\n' : pointer(),
          );
      }

      final ghOutFile = '${tmp.path}/github_output';
      final commitJob = jobsOf(goldenRegen)['commit-baselines'] as YamlMap;
      final r = Process.runSync(
        'bash',
        ['-c', stepRawRun(commitJob, 'Install')],
        workingDirectory: repoPath,
        environment: {
          'ARTIFACT_DIR': art,
          'EXPECTED_SHA': head,
          'GITHUB_OUTPUT': ghOutFile,
          'HOME': tmp.path,
          'PATH': Platform.environment['PATH']!,
        },
      );
      return (
        exitCode: r.exitCode,
        out: r.stdout.toString(),
        err: r.stderr.toString(),
        ghOut: File(ghOutFile).existsSync()
            ? File(ghOutFile).readAsStringSync()
            : '',
        repoPath: repoPath,
      );
    }

    test(
      'installs every present tree (dirs AND files), reports changed=true',
      () {
        final r = runInstall();
        expect(
          r.exitCode,
          0,
          reason:
              'the install step died on the rooted-layout artifact:\n${r.err}'
              '${r.err}',
        );
        for (final rel in presentTrees) {
          expect(
            File('${r.repoPath}/flutter_app/$rel').readAsStringSync(),
            pointer(),
            reason:
                're-captured baseline flutter_app/$rel was not installed '
                'from the artifact — the commit-back dropped it (gh-2829)',
          );
        }
        for (final rel in presentTrees) {
          expect(
            r.out,
            isNot(contains('$rel absent from the re-capture artifact')),
            reason:
                'every present tree must install — only trees absent from '
                'the artifact may skip',
          );
        }
        expect(
          r.ghOut,
          contains('changed=true'),
          reason:
              'a store/fastlane-only re-capture must report changed=true — '
              'the byte-identical detection must span every installed tree',
        );
      },
    );

    test('absent trees are skipped and repo state is not nuked', () {
      final r = runInstall();
      expect(r.exitCode, 0, reason: r.err);
      for (final rel in absentTrees) {
        expect(
          File('${r.repoPath}/flutter_app/$rel').existsSync(),
          isFalse,
          reason: 'install_tree must not create trees the artifact skipped',
        );
      }
      // Pre-existing repo files outside the installed trees survive.
      expect(
        File(
          '${r.repoPath}/flutter_app/fastlane/metadata/android/en-US/images/icon.png',
        ).readAsStringSync(),
        'repo-icon-untouched\n',
        reason:
            'the install must stay inside the trees it owns — icon.png is '
            'not part of the re-capture artifact and must survive',
      );
    });

    test('a raw PNG blob staged from the artifact trips the pointer guard', () {
      final r = runInstall(
        rawBlobAt: 'fastlane/metadata/android/ru-RU/images/featureGraphic.png',
      );
      expect(
        r.exitCode,
        isNot(0),
        reason:
            'a staged raw PNG blob (non-pointer) must fail the install — '
            'the factory must never reintroduce raw blobs',
      );
      // The ::error annotation is printed on the step's stdout.
      expect(r.out, contains('not a canonical Git LFS pointer'));
      expect(r.out, contains('file='));
      expect(r.ghOut, isNot(contains('changed=true')));
    });

    test('a settled repo (byte-identical artifact) reports changed=false', () {
      final r = runInstall(seedRepoWithPointers: true);
      expect(r.exitCode, 0, reason: 'the idempotent install died:\n${r.err}');
      expect(
        r.ghOut,
        contains('changed=false'),
        reason:
            'installing byte-identical baselines must report changed=false '
            'and skip the commit',
      );
    });
  });
}
