// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-3224 — size-budget failures still landed at RELEASE time (TestFlight /
// tag train), never at PR time, whenever the growth was non-projectable by
// the gh-2918 PR-delta math. Latest instance (issue #3194, daily run
// 53253172727, build-mobile.yml "Size manifest ratchet + wasm keep-set"):
//
//   GREW    +   5.4%  Payload/Runner.app/Frameworks/App.framework/App
//                     32992992 -> 34759776
//   GREW    +   7.2%  Payload/Runner.app/Frameworks/sqlite3.framework/sqlite3
//                     1648704 -> 1767952
//
// `size_project_pr.py` maps DECLARED flutter_assets only — Dart AOT and
// dependency frameworks are printed as a "coverage note" and were never
// gated pre-merge, so the PR merged green and the ratchet fired only in the
// release-shape IPA (the same class red'd the macOS tag train in gh-2910).
//
// Fix under test: the two ci.yml compile-proof legs flip to RELEASE builds
// and run the SAME `scripts/size_manifest.py check` gates as the release
// legs, on the PR head:
//   - `build-ios` → `flutter build ios --release --no-codesign`, the
//     #1331 coach_anny.glb fixture prune (release shape), the built
//     Runner.app zipped as Payload/ into an unsigned .ipa, then the
//     build-mobile.yml ratchet command + wasm keep-set loop verbatim;
//   - `build-macos` → `flutter build macos --release`, the build-macos.yml
//     release-shape prune (`prune_flutter_assets.sh assets/wasm
//     packages/js_widget_runtime/test`), the Fa.app zipped unsigned
//     (ditto -c -k), then the build-macos.yml gate command verbatim
//     (fa-macos-<arch>.tsv, --init-if-missing, arm64|x64 whitelist).
//
// The pins below are FAIL-CLOSED PARITY: they extract the actual
// `size_manifest.py check` invocations from BOTH the release workflow and
// the PR leg and compare them flag-by-flag, so the two can never drift
// apart into "PR green / release red" again. Both legs stay blocking
// through the quality-gate aggregate (the single required check).
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const ciWorkflow = '.github/workflows/ci.yml';
const mobileWorkflow = '.github/workflows/build-mobile.yml';
const macosWorkflow = '.github/workflows/build-macos.yml';

const iosJob = 'build-ios';
const macosJob = 'build-macos';

/// Step names the PR legs carry after the flip (asserted, so a rename
/// breaks THIS test, not the gate silently).
const iosBuildStep = 'flutter build ios (release, unsigned)';
const iosPruneStep = 'Prune never-loaded package test fixture (#1331)';
const iosGateStep = 'PR real-artifact size gate (iOS unsigned IPA, gh-3224)';
const macosBuildStep = 'flutter build macos (release)';
const macosPruneStep = 'Release-shape prune (#1096 size diet)';
const macosGateStep = 'PR real-artifact size gate (mac zip, gh-3224)';

/// The release legs' gate steps — the single source of truth the PR legs
/// must match flag-for-flag.
const releaseIosGateStep = 'Size manifest ratchet + wasm keep-set (#1331)';
const releaseMacosGateStep = 'Size manifest + budget gate (mac zip)';
const releaseMacosPackageStep = 'Package as DMG';

String read(String path) => File(path).readAsStringSync();

YamlMap jobsOf(String workflowPath) =>
    loadYaml(read(workflowPath))['jobs'] as YamlMap;

YamlMap jobOf(String workflowPath, String job) {
  final jobs = jobsOf(workflowPath);
  final found = jobs[job] as YamlMap?;
  expect(found, isNotNull, reason: '$workflowPath must carry the $job job');
  return found!;
}

List<YamlMap> stepsOf(YamlMap job) =>
    (job['steps'] as YamlList).whereType<YamlMap>().toList();

YamlMap stepOf(String workflowPath, String job, String stepName) {
  final found = stepsOf(
    jobOf(workflowPath, job),
  ).where((s) => s['name'] == stepName).toList();
  expect(
    found,
    hasLength(1),
    reason:
        'step "$stepName" not found (exactly once) in '
        '$workflowPath:$job',
  );
  return found.single;
}

String runOf(String workflowPath, String job, String stepName) =>
    stepOf(workflowPath, job, stepName)['run'] as String;

/// Joins `\`-continuations so one physical invocation is one line.
String joinContinuations(String run) =>
    run.replaceAll(RegExp(r'\\\s*\n\s*'), ' ');

/// One parsed `size_manifest.py check` invocation: the artifact reference
/// (expected to differ between legs) and the flags (expected to match).
final class CheckInvocation {
  final String artifactRef;

  /// `--flag` → values in order (append-style flags accumulate).
  final Map<String, List<String>> flags;

  /// Boolean switches (`--init-if-missing`), no value.
  final Set<String> switches;

  const CheckInvocation(this.artifactRef, this.flags, this.switches);
}

/// Shell-ish tokenizer: whitespace split that keeps quoted spans together.
List<String> tokenize(String line) {
  final re = RegExp(r'''(?:[^\s"']+|"[^"]*"|'[^']*')+''');
  return re.allMatches(line).map((m) => m.group(0)!).toList();
}

String unquote(String token) {
  final t = token.trim();
  if (t.length >= 2 &&
      ((t.startsWith('"') && t.endsWith('"')) ||
          (t.startsWith("'") && t.endsWith("'")))) {
    return t.substring(1, t.length - 1);
  }
  return t;
}

/// Parses every `python3 scripts/size_manifest.py check …` line of a run
/// block (continuations joined first).
List<CheckInvocation> checkInvocations(String run) {
  final invocations = <CheckInvocation>[];
  for (final line in joinContinuations(run).split('\n')) {
    if (!line.contains('scripts/size_manifest.py check')) continue;
    final tokens = tokenize(line);
    final checkIdx = tokens.indexOf('check');
    expect(checkIdx, greaterThan(0), reason: 'malformed invocation: $line');
    final artifactRef = unquote(tokens[checkIdx + 1]);
    final flags = <String, List<String>>{};
    final switches = <String>{};
    var i = checkIdx + 2;
    while (i < tokens.length) {
      final token = tokens[i];
      if (token.startsWith('--') && token.length > 2 && !token.contains('=')) {
        final name = token.substring(2);
        final next = i + 1 < tokens.length ? tokens[i + 1] : null;
        if (next != null && !next.startsWith('--')) {
          flags.putIfAbsent(name, () => []).add(unquote(next));
          i += 2;
        } else {
          switches.add(name);
          i += 1;
        }
      } else {
        i += 1;
      }
    }
    invocations.add(CheckInvocation(artifactRef, flags, switches));
  }
  return invocations;
}

/// The keep-set asset paths of a wasm keep-set loop (sorted, unique).
List<String> keepSetAssets(String run) => (RegExp(
  r'flutter_assets/assets/wasm/[\w.\-]+',
).allMatches(run).map((m) => m.group(0)!)).toSet().toList()..sort();

/// Trailing args of the release-shape prune call (comment lines cannot
/// match — the anchor requires the real `scripts/…` invocation). The
/// FIRST arg is the leg's own flutter_assets dir reference (the release
/// legs point it at their built artifact) — dropped, everything after it
/// must match flag-for-flag.
List<String> pruneArgs(String run) {
  final match = RegExp(
    r'^\s*(?:bash\s+)?scripts/prune_flutter_assets\.sh\s+(.*)$',
    multiLine: true,
  ).firstMatch(joinContinuations(run));
  expect(match, isNotNull, reason: 'no prune_flutter_assets.sh call found');
  final tokens = tokenize(match!.group(1)!).map(unquote).toList();
  expect(tokens, isNotEmpty, reason: 'prune call carries no args');
  return tokens.skip(1).toList();
}

/// Compares two gate invocations flag-for-flag. The artifact reference is
/// the ONLY allowed difference (each leg names its own build output).
void expectFlagParity(CheckInvocation pr, CheckInvocation release) {
  expect(
    pr.flags,
    release.flags,
    reason:
        'the PR-level gate must invoke size_manifest.py check with the '
        'SAME budget/threshold semantics as the release gate (single '
        'source: the script) — a one-sided flag drift is the exact '
        '"PR green / release red" class gh-3224 closes',
  );
  expect(
    pr.switches,
    release.switches,
    reason: 'boolean switches must match the release gate too',
  );
}

void main() {
  group('gh-3224: build-ios is the PR-level real-artifact iOS size gate', () {
    test('the leg builds the RELEASE artifact unsigned, not debug', () {
      final run = runOf(ciWorkflow, iosJob, iosBuildStep);
      expect(
        run,
        contains('flutter build ios --release --no-codesign'),
        reason:
            'AOT weight (App.framework/App) only exists in a release '
            'build — a debug compile proof cannot measure the #3194 '
            'growth class, so the gate must run on '
            '`flutter build ios --release --no-codesign`',
      );
      expect(
        run.contains('--debug'),
        isFalse,
        reason: 'the debug build must be gone, not paired',
      );
    });

    test('the #1331 fixture prune runs BEFORE the build (release shape)', () {
      final steps = stepsOf(jobOf(ciWorkflow, iosJob));
      final pruneIdx = steps.indexWhere((s) => s['name'] == iosPruneStep);
      final buildIdx = steps.indexWhere((s) => s['name'] == iosBuildStep);
      expect(pruneIdx, isNonNegative, reason: 'prune step missing');
      expect(buildIdx, isNonNegative);
      expect(
        pruneIdx,
        lessThan(buildIdx),
        reason:
            'build-mobile.yml prunes coach_anny.glb BEFORE the build so '
            'it never enters the bundle — the PR artifact must match '
            'that release shape or the fa-ios.tsv comparison is against '
            'a different artifact family',
      );
      // Same prune body as the release leg: resolve js_widget_runtime from
      // package_config.json and delete the fixture.
      final run = steps[pruneIdx]['run'] as String;
      expect(run, contains('js_widget_runtime'));
      expect(run, contains('coach_anny.glb'));
    });

    test('the gate command matches build-mobile.yml flag-for-flag '
        '(fail-closed parity)', () {
      final prInvocations = checkInvocations(
        runOf(ciWorkflow, iosJob, iosGateStep),
      );
      final releaseInvocations = checkInvocations(
        runOf(mobileWorkflow, 'build-ios', releaseIosGateStep),
      );
      expect(prInvocations, hasLength(1), reason: 'one iOS gate invocation');
      expect(
        releaseInvocations,
        hasLength(1),
        reason: 'the release leg ratchet must stay single-invocation',
      );
      expectFlagParity(prInvocations.single, releaseInvocations.single);
      expect(
        prInvocations.single.artifactRef.endsWith('.ipa'),
        isTrue,
        reason:
            'the PR gate must check the same artifact FAMILY as the '
            'release gate — an unsigned Payload/Runner.app zipped as '
            '.ipa, not a bare .app dir',
      );
    });

    test('the wasm keep-set loop matches the release leg exactly', () {
      final prRun = runOf(ciWorkflow, iosJob, iosGateStep);
      final releaseRun = runOf(mobileWorkflow, 'build-ios', releaseIosGateStep);
      expect(
        keepSetAssets(prRun),
        keepSetAssets(releaseRun),
        reason:
            'the js-apps WASM runtime keep-set (owner directive, #1331) '
            'must be pinned identically on the PR leg — a dropped row '
            'here lets an evicted .wasm merge green and red at '
            'TestFlight',
      );
      expect(keepSetAssets(prRun), isNotEmpty);
    });

    test('the gate step is failing, not advisory', () {
      final step = stepOf(ciWorkflow, iosJob, iosGateStep);
      final run = step['run'] as String;
      expect(
        run.contains('set -euo pipefail'),
        isTrue,
        reason: 'a gate exit 1 must fail the leg (no `|| true` armor)',
      );
      expect(
        step['continue-on-error'],
        isNull,
        reason: 'continue-on-error would make the gate advisory',
      );
      expect(
        run.contains('|| true'),
        isFalse,
        reason: 'no swallowed exit codes in the gate',
      );
    });
  });

  group('gh-3224: build-macos is the PR-level real-artifact mac size gate', () {
    test('the leg builds RELEASE, not debug', () {
      final run = runOf(ciWorkflow, macosJob, macosBuildStep);
      expect(
        run,
        contains('flutter build macos --release'),
        reason:
            'the release build produces the Fa.app shape the mac floors '
            'were seeded from (build-macos.yml package step); a debug '
            'build proves compilation but not size',
      );
      expect(
        run.contains('--debug'),
        isFalse,
        reason: 'the debug build must be gone, not paired',
      );
    });

    test('the release build is pinned to the gate arch '
        '(FLUTTER_XCODE_ARCHS — the single-arch shape the floors '
        'were seeded from)', () {
      final run = runOf(ciWorkflow, macosJob, macosBuildStep);
      expect(
        run,
        contains('FLUTTER_XCODE_ARCHS="\$ARCH" flutter build macos --release'),
        reason:
            'build-macos.yml builds each baseline with '
            'FLUTTER_XCODE_ARCHS="\$ARCH" (matrix.arch), so every '
            'fa-macos-<arch>.tsv floor is a SINGLE-arch artifact. An '
            'unpinned `flutter build macos --release` defaults to a '
            'universal (arm64+x86_64) fat binary and roughly doubles '
            'every Mach-O row — the gate then reds on artifact SHAPE, '
            'not on real growth (first PR run: App 31373184 -> '
            '63995440, FlutterMacOS 14768848 -> 30251712, '
            'libonnxruntime 31679008 -> 67415448, MacOS/Fa 18686976 -> '
            '38453296 — all ~+100% on 12 lines).',
      );
      expect(
        run.contains('ARCH="\$(uname -m)"'),
        isTrue,
        reason:
            'the build step derives the same runner arch the gate '
            'whitelists, so the pinned Xcode arch always matches the '
            'baseline being compared',
      );
    });

    test('the release-shape prune matches build-macos.yml exactly', () {
      final prArgs = pruneArgs(runOf(ciWorkflow, macosJob, macosPruneStep));
      final releaseArgs = pruneArgs(
        runOf(macosWorkflow, 'build-macos', releaseMacosPackageStep),
      );
      expect(
        prArgs,
        releaseArgs,
        reason:
            'the PR zip must carry the same #1096 size diet as the '
            'release zip (assets/wasm + js_widget_runtime/test cut '
            'inside flutter_assets) or the fa-macos-<arch>.tsv floors '
            'compare different artifact families',
      );
    });

    test('the gate command matches build-macos.yml flag-for-flag '
        '(fail-closed parity)', () {
      final prInvocations = checkInvocations(
        runOf(ciWorkflow, macosJob, macosGateStep),
      );
      final releaseInvocations = checkInvocations(
        runOf(macosWorkflow, 'build-macos', releaseMacosGateStep),
      );
      expect(prInvocations, hasLength(1), reason: 'one mac gate invocation');
      expect(releaseInvocations, hasLength(1));
      // The arch placeholder differs by naming (release leg reads the
      // package step output, the PR leg derives it from the runner) —
      // normalize both to <arch> before the flag comparison.
      CheckInvocation normalize(CheckInvocation i) {
        String norm(String v) => v
            .replaceAll(RegExp(r'\$\{\{[^}]*baseline_arch[^}]*\}\}'), '<arch>')
            .replaceAll(RegExp(r'\$\{?BASELINE_ARCH\}?'), '<arch>');
        return CheckInvocation(
          i.artifactRef,
          i.flags.map((k, vs) => MapEntry(k, vs.map(norm).toList())),
          i.switches,
        );
      }

      expectFlagParity(
        normalize(prInvocations.single),
        normalize(releaseInvocations.single),
      );
      expect(
        prInvocations.single.artifactRef.endsWith('.zip'),
        isTrue,
        reason:
            'the PR gate checks the mac ZIP (release-shape artifact), '
            'not the bare .app',
      );
    });

    test('the arch whitelist (arm64|x64, unknown arch FAILS) is carried', () {
      final run = runOf(ciWorkflow, macosJob, macosGateStep);
      expect(
        run.contains('arm64|x64'),
        isTrue,
        reason:
            'the release gate fails loudly on an arch with no baseline '
            'mapping (never self-seeds green) — the PR leg must carry '
            'the same whitelist',
      );
    });

    test('the gate step is failing, not advisory', () {
      final step = stepOf(ciWorkflow, macosJob, macosGateStep);
      final run = step['run'] as String;
      expect(
        run.contains('set -euo pipefail'),
        isTrue,
        reason: 'a gate exit 1 must fail the leg',
      );
      expect(step['continue-on-error'], isNull);
      expect(run.contains('|| true'), isFalse);
    });
  });

  group('gh-3224: the real-artifact gates block the merge', () {
    test('both legs stay quality-gate platform-class inputs', () {
      final gate = jobOf(ciWorkflow, 'quality-gate');
      final needs = gate['needs'];
      final needsList = needs is YamlList
          ? needs.map((n) => n.toString()).toList()
          : [needs!.toString()];
      expect(needsList, contains(iosJob));
      expect(needsList, contains(macosJob));
      // The legs themselves must not be advisory.
      expect(jobOf(ciWorkflow, iosJob)['continue-on-error'], isNull);
      expect(jobOf(ciWorkflow, macosJob)['continue-on-error'], isNull);
    });
  });
}
