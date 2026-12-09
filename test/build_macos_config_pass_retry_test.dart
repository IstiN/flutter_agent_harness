// gh-2726 — bounded config-pass retry for the macOS SwiftPM floor bump.
//
// Incident (run 48319134389, the v1.0.864 producer behind ci-red gh-2726):
// the no-sandbox lane's `flutter build macos --config-only` pass lost the
// best-effort generated-floor bump — flutter_tools raises the generated
// FlutterGeneratedPluginSwiftPackage floor from its 12.0 default to the
// app's MACOSX_DEPLOYMENT_TARGET only when a silent `xcodebuild
// -showBuildSettings` read succeeds (3-min timeout, 1 retry, failures
// SWALLOWED → empty settings → bump skipped, build_macos.dart:182 →
// SwiftPackageManager.updateMinimumDeployment). 25 minutes earlier the
// SAME job's first config pass bumped fine (`generated floor 14.0`, gate
// OK 14:55:37, full release build green) and the sibling x86_64 lane
// started later and passed: the skip is a PER-INVOCATION FLAKE, not drift.
// One skip failed the gh-1814 gate (correctly — fail-closed), reddened the
// whole build-macos producer, and the train published without the macOS
// app set. The gate's own remediation line prescribes exactly what this
// fix implements: "re-run the config pass".
//
// The mechanism under test is scripts/build_macos_config_pass.sh: it
// drives `flutter build macos --config-only` +
// scripts/assert_macos_min_platform.sh and, when (and ONLY when) the gate
// fails with the generated-floor signature, retries the config pass — each
// pass re-rolls the showBuildSettings read (the migration early-returns on
// an already-migrated pbxproj and updateMinimumDeployment never
// downgrades, so retries converge on the already-generated manifest).
// Exhausted retries still fail loud through the gate itself.
//
// The `flutter` binary is a test stub on PATH (FA_TEST_STUB_DIR): each
// `build macos --config-only` invocation writes the generated
// Package.swift floor from the scenario's floors.txt line N (last line
// repeats), so the scenarios below drive every branch of the wrapper
// without macOS. The gate is the REAL script run against a fixture tree
// (the makeTree/addSpmState shape of test/macos_min_platform_gate_test.dart).
//
//   AC0  the wrapper is present, +x, shebang'd, invokes config-only and
//        the gate, and bounds the retries (default 3 attempts);
//   AC1  THE gh-2726 REPRODUCTION — the first config pass skips the bump
//        (floor 12.0), the second lands (14.0): the wrapper exits 0 after
//        exactly 2 config passes;
//   AC2  a persistent skip exhausts the bounded attempts and fails LOUD:
//        non-zero exit after exactly N passes with the gate's floor error
//        and the wrapper's exhaustion error in the output;
//   AC3  a NON-floor gate failure (real drift: Podfile platform ≠ 14.0)
//        exits on the FIRST pass — no retry budget burned on drift;
//   AC4  a first-try success runs exactly ONE config pass;
//   AC5  the attempts argument is honored (attempts=2 → 2 passes);
//   AC6  the wrapper refuses to run outside flutter_app (no cwd assumption
//        can gate the wrong tree — a missing macos/ dir fails fast before
//        any flutter invocation).
import 'dart:io';

import 'package:test/test.dart';

const wrapperPath = 'scripts/build_macos_config_pass.sh';
const gatePath = 'scripts/assert_macos_min_platform.sh';
const appMin = '14.0';

String pbxprojWithMarker() =>
    '''
		33CC10F9 /* Debug */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				MACOSX_DEPLOYMENT_TARGET = $appMin;
			};
			name = Debug;
		};
		33CC10FA /* Release */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				MACOSX_DEPLOYMENT_TARGET = $appMin;
			};
			name = Release;
		};
		338D0CE9 /* Profile */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				MACOSX_DEPLOYMENT_TARGET = $appMin;
			};
			name = Profile;
		};
			productName = FlutterGeneratedPluginSwiftPackage;
''';

Directory makeTree({String podfilePlatform = appMin, String? initialFloor}) {
  final dir = Directory.systemTemp.createTempSync('fah_config_pass_retry');
  addTearDown(() => dir.deleteSync(recursive: true));
  File('${dir.path}/flutter_app/macos/Runner.xcodeproj/project.pbxproj')
    ..createSync(recursive: true)
    ..writeAsStringSync(pbxprojWithMarker());
  File('${dir.path}/flutter_app/macos/Podfile')
    ..createSync()
    ..writeAsStringSync("platform :osx, '$podfilePlatform'\n");
  // The vendored plugin rides the CocoaPods half of the hybrid lane: its
  // SwiftPM manifest stays deleted (gh-1798).
  Directory(
    '${dir.path}/vendor/flutter_inappwebview_macos/macos/flutter_inappwebview_macos',
  ).createSync(recursive: true);
  if (initialFloor != null) {
    writeGeneratedFloor(dir, initialFloor);
  }
  return dir;
}

void writeGeneratedFloor(Directory tree, String floor) {
  File(
      '${tree.path}/flutter_app/macos/Flutter/ephemeral/Packages'
      '/FlutterGeneratedPluginSwiftPackage/Package.swift',
    )
    ..createSync(recursive: true)
    ..writeAsStringSync(
      'let package = Package(\n  platforms: [.macOS("$floor")],\n)\n',
    );
}

String readGeneratedFloor(Directory tree) {
  final manifest = File(
    '${tree.path}/flutter_app/macos/Flutter/ephemeral/Packages'
    '/FlutterGeneratedPluginSwiftPackage/Package.swift',
  );
  return RegExp(
    r'\.macOS\("([0-9.]+)"\)',
  ).firstMatch(manifest.readAsStringSync())!.group(1)!;
}

/// A stub `flutter` on PATH: `build macos --config-only` writes the
/// generated manifest floor from the next line of floors.txt (the last
/// line repeats) and bumps the invocation counter. Everything else fails
/// LOUD — the wrapper under test must only ever drive the config pass.
Directory makeStubFlutter(Directory tree, List<String> floors) {
  final stubDir = Directory.systemTemp.createTempSync('fah_config_pass_stub');
  addTearDown(() => stubDir.deleteSync(recursive: true));
  File(
    '${stubDir.path}/floors.txt',
  ).writeAsStringSync('${floors.join('\n')}\n');
  File('${stubDir.path}/count').writeAsStringSync('0');
  final stub = File('${stubDir.path}/flutter')
    ..writeAsStringSync('''
#!/bin/bash
# Test stub for build_macos_config_pass_retry_test.dart — NOT a real flutter.
set -euo pipefail
stub_dir="\$FA_TEST_STUB_DIR"
if [ "\${1:-}" = "build" ] && [ "\${2:-}" = "macos" ] && [ "\${3:-}" = "--config-only" ]; then
  n=\$(( \$(cat "\$stub_dir/count") + 1 ))
  printf '%s\n' "\$n" > "\$stub_dir/count"
  floor="\$(sed -n "\${n}p" "\$stub_dir/floors.txt")"
  [ -n "\$floor" ] || floor="\$(tail -1 "\$stub_dir/floors.txt")"
  printf 'let package = Package(\n  platforms: [.macOS("%s")],\n)\n' "\$floor" \\
    > "\$PWD/macos/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage/Package.swift"
  exit 0
fi
echo "stub flutter: unexpected args: \$*" >&2
exit 97
''');
  Process.runSync('chmod', ['+x', stub.path]);
  return stubDir;
}

ProcessResult runWrapper(
  Directory tree,
  Directory stubDir, {
  String min = appMin,
  int? attempts,
  String? attemptsArg,
  String? cwdOverride,
}) {
  final resolvedAttempts =
      attemptsArg ?? (attempts == null ? null : '$attempts');
  final args = <String>[
    File(wrapperPath).absolute.path,
    min,
    ?resolvedAttempts,
  ];
  final env = <String, String>{
    ...Platform.environment,
    'PATH': '${stubDir.path}:${Platform.environment['PATH'] ?? ''}',
    'FA_TEST_STUB_DIR': stubDir.path,
  };
  return Process.runSync(
    'bash',
    args,
    workingDirectory: cwdOverride ?? '${tree.path}/flutter_app',
    environment: env,
  );
}

void main() {
  test('AC0a — wrapper exists, is executable, shebang\'d', () {
    final script = File(wrapperPath);
    expect(script.existsSync(), isTrue, reason: '$wrapperPath must exist');
    final mode = FileStat.statSync(wrapperPath).mode;
    expect(mode & 0x49, isNot(0), reason: 'the workflow invokes it directly');
    expect(
      read(wrapperPath).startsWith('#!'),
      isTrue,
      reason: 'needs a shebang',
    );
  });

  test('AC0b — wrapper drives the real config pass + the real gate, '
      'bounded', () {
    final script = read(wrapperPath);
    expect(
      script,
      contains('flutter build macos --config-only'),
      reason:
          'the gate must judge the state a REAL tool pass produced — the '
          'wrapper drives the same config-only invocation the lanes ran '
          'bare before gh-2726',
    );
    expect(
      script,
      contains('assert_macos_min_platform.sh'),
      reason:
          'the retry must be judged by the gh-1814 gate itself, never '
          'by a re-implemented floor check',
    );
    expect(
      RegExp(r':-3\}').hasMatch(script),
      isTrue,
      reason:
          'the attempt bound defaults to 3 (observed skip rate ≈ 1/6 '
          'passes → residual miss ≈ 0.3%, worst-case +2 config passes)',
    );
    expect(
      script.contains('is below the app floor'),
      isTrue,
      reason:
          'the retry must trigger ONLY on the generated-floor signature — '
          'any other gate failure is real drift and must exit immediately',
    );
  });

  test('AC1 — gh-2726 reproduction: bump skips once, lands on the retry '
      '(exit 0, 2 passes)', () {
    final tree = makeTree(initialFloor: '12.0');
    final stubDir = makeStubFlutter(tree, ['12.0', '14.0']);
    final r = runWrapper(tree, stubDir);
    expect(
      r.exitCode,
      0,
      reason:
          'the incident shape: first pass loses the showBuildSettings dice '
          'roll (floor 12.0), the retry re-rolls and lands 14.0 — the '
          'config-pass stage is recoverable and must NOT red the lane',
    );
    expect(
      File('${stubDir.path}/count').readAsStringSync().trim(),
      '2',
      reason: 'exactly one retry — the pass that landed must stop the loop',
    );
    expect(r.stdout, contains('min-platform gate: OK'));
    expect(readGeneratedFloor(tree), '14.0');
  });

  test('AC2 — persistent skip exhausts the bound and fails LOUD', () {
    final tree = makeTree(initialFloor: '12.0');
    final stubDir = makeStubFlutter(tree, ['12.0']);
    final r = runWrapper(tree, stubDir);
    expect(r.exitCode, isNot(0), reason: 'fail-closed is preserved');
    expect(
      File('${stubDir.path}/count').readAsStringSync().trim(),
      '3',
      reason: 'default bound: exactly 3 config passes, no infinite loop',
    );
    expect(
      r.stdout,
      contains('floor 12.0 is below the app floor 14.0'),
      reason:
          'the gate\'s loud error must surface — the exhausted retry '
          'never degrades into a quiet exit',
    );
    expect(
      '${r.stdout}${r.stderr}',
      contains('exhausted'),
      reason: 'the wrapper names the exhaustion explicitly',
    );
  });

  test('AC3 — non-floor gate failure (real drift) exits on the FIRST pass, '
      'no retry', () {
    final tree = makeTree(podfilePlatform: '13.0', initialFloor: '14.0');
    final stubDir = makeStubFlutter(tree, ['14.0']);
    final r = runWrapper(tree, stubDir);
    expect(r.exitCode, isNot(0));
    expect(
      File('${stubDir.path}/count').readAsStringSync().trim(),
      '1',
      reason:
          'a Podfile-platform drift is NOT the flaky bump — retrying a '
          'real drift wastes build minutes and buries the diagnosis',
    );
    expect(r.stdout, contains('must keep \'platform :osx'));
  });

  test('AC4 — first-try success runs exactly ONE config pass', () {
    final tree = makeTree(initialFloor: '14.0');
    final stubDir = makeStubFlutter(tree, ['14.0']);
    final r = runWrapper(tree, stubDir);
    expect(r.exitCode, 0);
    expect(File('${stubDir.path}/count').readAsStringSync().trim(), '1');
  });

  test('AC5 — the attempts argument is honored', () {
    final tree = makeTree(initialFloor: '12.0');
    final stubDir = makeStubFlutter(tree, ['12.0']);
    final r = runWrapper(tree, stubDir, attempts: 2);
    expect(r.exitCode, isNot(0));
    expect(File('${stubDir.path}/count').readAsStringSync().trim(), '2');
  });

  test('AC6 — refuses to run outside flutter_app (no wrong-tree gating)', () {
    final tree = makeTree(initialFloor: '12.0');
    final stubDir = makeStubFlutter(tree, ['14.0']);
    final r = runWrapper(tree, stubDir, cwdOverride: tree.path);
    expect(r.exitCode, isNot(0));
    expect(
      File('${stubDir.path}/count').readAsStringSync().trim(),
      '0',
      reason:
          'the guard must fire before any flutter invocation — a wrapper '
          'run from the wrong cwd would config-pass or gate the wrong tree',
    );
    expect(r.stderr, contains('flutter_app'));
  });

  test('AC7 — a malformed attempts argument fails loud BEFORE the first '
      'pass (review digest, gh-2726 rework)', () {
    final tree = makeTree(initialFloor: '12.0');
    // A non-numeric attempts arg used to make the `[ "$attempt" -ge ... ]`
    // exhaust check ERROR inside the retry branch: the exhaust guard never
    // fired and the wrapper looped config passes until the job timeout
    // (review sandbox repro: 1149 passes/25 s). Both wired call sites pass
    // no arg (default 3) — this is operator-misuse armor, and it must be
    // fail-loud at parse time, never a silent infinite loop. (An EMPTY arg
    // is not in the list: `${2:-3}` deliberately falls back to the default.)
    for (final bad in ['abc', '3.5', '0', '-1']) {
      final stubDir = makeStubFlutter(tree, ['14.0']);
      final r = runWrapper(tree, stubDir, attemptsArg: bad);
      expect(
        r.exitCode,
        isNot(0),
        reason: 'attempts="$bad" must fail loud, never loop',
      );
      expect(r.stderr, contains('MAX_ATTEMPTS'));
      expect(
        File('${stubDir.path}/count').readAsStringSync().trim(),
        '0',
        reason: 'the guard must fire before any config pass',
      );
    }
  });
}

String read(String path) => File(path).readAsStringSync();
