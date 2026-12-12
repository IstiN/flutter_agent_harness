// gh-2742 — the v1.0.872 release train went red on the "Build Windows
// installer" producer: build-windows.yml's `build-windows` job
// (`runs-on: windows-latest`) died inside the subosito/flutter-action
// (v2.23.0, SHA-pinned) setup step with
// `setup.sh: line 54: unzip: command not found` → exit 127. v2.23.0's
// setup.sh extracts the Flutter SDK archive with a bare `unzip -q -o`
// for `*.zip` releases, and the hosted windows-2025/windows-latest
// image `20261207.335.1` dropped `unzip` from PATH: Git for Windows
// bumped 2.56.1.windows.1 → 2.56.1.windows.2 and no longer ships
// unzip.exe (actions/runner-images#15504, git-for-windows/git#6585,
// subosito/flutter-action#408; the tar.exe-fallback fix #409 is not
// merged/released yet). The identical pin was green on 2026-12-10/11 —
// pure hosted-image drift. One dead producer red the whole train:
// no fa-setup-windows-x64.exe/fa-app-windows-x64.zip/MSIX → the gh-1832
// required-assets checksum gate fails and the vpinned provenance gate
// 404s on the same missing asset.
//
// The same 127 fired on the 2026-12-12 nightly windows leg
// (nightly.yml build-release, matrix target windows) — and the
// ci.yml flutter-app-lock-smoke windows leg carries the identical
// latent site (flutter-action runs unconditionally across its linux/
// windows matrix). The cure is per-site and identical: provision unzip
// through the image's preinstalled Chocolatey BEFORE the flutter-action
// step (`choco install -y unzip` lands an Info-ZIP shim in
// C:\ProgramData\chocolatey\bin — already on PATH and inherited by the
// action's Git Bash setup.sh). Ubuntu/macos images still ship unzip, so
// provisioning there is unnecessary — the guard accepts a windows-
// gated `if:` so shared-matrix steps only provision on windows legs.
//
// Deliberately YAML-level asserts (the ci_mobile_sdk_pin_guard_test /
// ci_android_gradle_retry_guard_test static pattern — a future
// windows-runner flutter-action site must red here, not re-enter the
// missing-unzip roulette):
//  AC1  every job on a windows runner that installs Flutter through
//       subosito/flutter-action has a provisioning step BEFORE it whose
//       run installs `unzip` via Chocolatey (a shared-matrix site may
//       gate the step to windows legs through its `if:`),
//  AC2  a gated provisioning step's `if:` actually fires on windows
//       (mentions 'windows') — a linux-only gate would leave the windows
//       leg unprotected while the guard looks satisfied,
//  AC3  the provisioning is non-interactive (`-y`/`--yes`) — a prompt on
//       a CI step would hang to the job ceiling instead of failing fast,
//  AC4  the guard still finds the three known sites (build-windows.yml
//       build-windows, ci.yml flutter-app-lock-smoke, nightly.yml
//       build-release) — a rename/removal must update this guard, not
//       silently retire the protection.
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const flutterActionPrefix = 'subosito/flutter-action@';
const workflowsDir = '.github/workflows';

/// Every subosito/flutter-action step across the repo's workflows whose
/// job can land on a windows-hosted runner: either `runs-on` mentions
/// windows directly, or the job is matrix-driven (`${{ matrix.… }}`)
/// and at least one matrix entry pins a windows runner.
List<FlutterActionSite> windowsFlutterActionSites() {
  final found = <FlutterActionSite>[];
  for (final path
      in Directory(workflowsDir)
          .listSync()
          .where((e) => e.path.endsWith('.yml'))
          .map((e) => e.path)
          .toList()
        ..sort()) {
    final yaml = loadYaml(File(path).readAsStringSync()) as YamlMap;
    final jobs = yaml['jobs'] as YamlMap;
    for (final jobEntry in jobs.entries) {
      final job = jobEntry.value as YamlMap;
      final steps = job['steps'] as YamlList? ?? const [];
      final matrixTargetsWindows = matrixPinsWindowsRunner(job);
      for (var i = 0; i < steps.length; i++) {
        final step = steps[i] as YamlMap;
        final uses = step['uses'];
        if (uses is! String || !uses.startsWith(flutterActionPrefix)) {
          continue;
        }
        final runsOn = job['runs-on'];
        // Stringify BEFORE matching: list-form `runs-on: [windows-latest]`
        // parses as a YamlList and a `is String` check would silently skip
        // it — an unprotected windows site would land green (review round
        // 1, PRRT_kwDOTXdlLc7DQ-ZB). '[self-hosted, macos-m5]' and
        // 'ubuntu-latest' contain no 'windows' — no false positives.
        final directWindows = '$runsOn'.contains('windows');
        if (directWindows || matrixTargetsWindows) {
          found.add(
            FlutterActionSite(
              path: path,
              job: jobEntry.key as String,
              stepIndex: i,
              matrixDriven: matrixTargetsWindows,
            ),
          );
        }
      }
    }
  }
  return found;
}

/// True when the job's `runs-on` interpolates the matrix and at least
/// one include/entry value names a windows runner.
bool matrixPinsWindowsRunner(YamlMap job) {
  final runsOn = job['runs-on'];
  if (runsOn is! String || !runsOn.contains('matrix.')) return false;
  final strategy = job['strategy'] as YamlMap?;
  final matrix = strategy?['matrix'] as YamlMap?;
  if (matrix == null) return false;
  for (final entry in matrix.entries) {
    final value = entry.value;
    if (value is YamlList) {
      for (final item in value) {
        if ('$item'.contains('windows')) return true;
      }
    } else if (value is YamlMap) {
      for (final sub in value.values) {
        if (sub is YamlList) {
          for (final item in sub) {
            if ('$item'.contains('windows')) return true;
          }
        } else if ('$sub'.contains('windows')) {
          return true;
        }
      }
    } else if ('$value'.contains('windows')) {
      return true;
    }
  }
  return false;
}

class FlutterActionSite {
  const FlutterActionSite({
    required this.path,
    required this.job,
    required this.stepIndex,
    required this.matrixDriven,
  });

  final String path;
  final String job;
  final int stepIndex;
  final bool matrixDriven;

  String get id => '$path:$job';
}

/// True when a step's `run:` provisions unzip through Chocolatey.
bool provisionsUnzipViaChoco(YamlMap step) {
  final run = step['run'];
  if (run is! String) return false;
  return run.contains('unzip') && run.contains('choco install');
}

void main() {
  test('every windows-runner flutter-action site is preceded by an '
      'unzip provisioning step (gh-2742: 20261207+ windows image dropped '
      'unzip)', () {
    final sites = windowsFlutterActionSites();
    expect(
      sites.map((s) => s.id),
      knownWindowsFlutterActionSites.toSet(),
      reason:
          'the windows flutter-action site map changed — update the '
          'guard in the same PR (a dropped site may mean the protection '
          'silently retired; a new site needs its provisioning step)',
    );

    for (final site in sites) {
      final yaml = loadYaml(File(site.path).readAsStringSync()) as YamlMap;
      final jobSteps =
          ((yaml['jobs'] as YamlMap)[site.job] as YamlMap)['steps'] as YamlList;
      final before = jobSteps
          .take(site.stepIndex)
          .map((s) => s as YamlMap)
          .where(provisionsUnzipViaChoco)
          .toList();
      expect(
        before,
        isNotEmpty,
        reason:
            '${site.id} installs Flutter via $flutterActionPrefix '
            'at step ${site.stepIndex + 1} with NO unzip provisioning '
            'before it — the 20261207+ windows-latest image ships no '
            'unzip, so the action\'s setup.sh dies with exit 127 '
            '(gh-2742). Add a `choco install -y unzip` step before the '
            'action (gate shared-matrix sites with an `if:` that '
            'mentions windows; drop the steps when flutter-action '
            'releases the #409 tar.exe fallback and re-pin).',
      );
    }
  });

  test('a gated provisioning step fires on the windows leg (its if: '
      'mentions windows)', () {
    for (final site in windowsFlutterActionSites()) {
      final yaml = loadYaml(File(site.path).readAsStringSync()) as YamlMap;
      final jobSteps =
          ((yaml['jobs'] as YamlMap)[site.job] as YamlMap)['steps'] as YamlList;
      final provisioners = jobSteps
          .take(site.stepIndex)
          .map((s) => s as YamlMap)
          .where(provisionsUnzipViaChoco)
          .toList();
      for (final step in provisioners) {
        final gate = step['if'];
        if (gate is! String) continue; // unconditional: always fires
        expect(
          gate.contains('windows'),
          isTrue,
          reason:
              '${site.id} gates its unzip provisioning with '
              '"$gate" — a gate that never fires on windows runners '
              'leaves the windows leg in the missing-unzip roulette',
        );
      }
    }
  });

  test('the unzip provisioning is non-interactive (choco -y)', () {
    var provisioners = 0;
    for (final site in windowsFlutterActionSites()) {
      final yaml = loadYaml(File(site.path).readAsStringSync()) as YamlMap;
      final jobSteps =
          ((yaml['jobs'] as YamlMap)[site.job] as YamlMap)['steps'] as YamlList;
      for (final s in jobSteps.take(site.stepIndex)) {
        final step = s as YamlMap;
        if (!provisionsUnzipViaChoco(step)) continue;
        provisioners++;
        final run = step['run'] as String;
        expect(
          run.contains('-y') || run.contains('--yes'),
          isTrue,
          reason:
              'choco install for unzip at ${site.id} is interactive — '
              'a prompt in CI hangs to the job ceiling instead of '
              'failing fast',
        );
      }
    }
    expect(
      provisioners,
      greaterThan(0),
      reason:
          'no unzip provisioning step found anywhere — the guard '
          'covers nothing',
    );
  });
}

/// The three windows flutter-action sites known at the time of writing:
/// a future site (or a rename) must update this map in the same PR.
const knownWindowsFlutterActionSites = {
  '.github/workflows/build-windows.yml:build-windows',
  '.github/workflows/ci.yml:flutter-app-lock-smoke',
  '.github/workflows/nightly.yml:build-release',
};
