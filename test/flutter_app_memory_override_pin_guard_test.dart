// PR #2802 (gh-2800 phase 2+3) bumped the harness root `pubspec.yaml` to
// `flutter_agent_memory: ^0.3.1` (the 0.2.6 write contract + 0.3.x
// retrieval surface: `rememberNote`/`previewNote`/`mergeRecords`,
// `MemoryRecord.sensitive`, `store.search`, `withSensitiveFlag`) but left
// the `flutter_app/pubspec.yaml` `dependency_overrides` entry at the old
// `^0.2.4`. Because flutter_app consumes the harness core via
// `path: ../` and every flutter_app lane (cli_visual PTY tests, web
// tests, office add-in suite, `flutter build web`, the Android APK
// build, `build_browser_ext.sh --with-app`) compiles the harness
// sources through that path dependency, the override downgraded the
// memory API surface under the harness code itself: six CI checks went
// red with `The method 'mergeRecords' isn't defined for the type
// 'KBMemoryStore'`-style errors pointing at
// `.pub-cache/hosted/pub.dev/flutter_agent_memory-0.2.4/`. CI resolves
// flutter_app against the COMMITTED lockfile (gh-1265 discipline), so
// the bump must move BOTH pubspec entries AND the regenerated
// flutter_app lockfile in the same PR — the same one-lockfile skew that
// bit gh-2126 for the Flutter SDK/test_api pins.
//
// Deliberately YAML-level asserts (the ci_mobile_sdk_pin_guard /
// store_automation_guard static pattern):
//  AC1  flutter_app's `dependency_overrides.flutter_agent_memory` equals
//       the root harness constraint — the two constraints move together,
//       because the harness sources are compiled inside the flutter_app
//       graph and must never see an older package than root resolves,
//  AC2  the committed flutter_app/pubspec.lock pins flutter_agent_memory
//       to a version satisfying that constraint — the lockfile stays in
//       sync with the YAML (CI fail-fasts on a skew with
//       `--enforce-lockfile`).
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const rootPubspecPath = 'pubspec.yaml';
const appPubspecPath = 'flutter_app/pubspec.yaml';
const appLockPath = 'flutter_app/pubspec.lock';

String memoryConstraint(YamlMap pubspec, String key) {
  final node = pubspec[key] as YamlMap?;
  expect(
    node,
    isNotNull,
    reason:
        '$key is missing the flutter_agent_memory entry entirely — '
        'if the override was removed on purpose, update this guard in '
        'the same PR.',
  );
  return node!['flutter_agent_memory'].toString();
}

Version parseConstraint(String constraint) {
  final match = RegExp(r'\^(\d+\.\d+\.\d+)').firstMatch(constraint);
  expect(
    match,
    isNotNull,
    reason:
        'Expected a caret constraint like `^0.3.1`, got `$constraint` — '
        'a non-caret (or exact-pin) range needs this guard reworked, not '
        'silently skipped.',
  );
  return Version.parse(match!.group(1)!);
}

void main() {
  final rootPubspec =
      loadYaml(File(rootPubspecPath).readAsStringSync()) as YamlMap;
  final appPubspec =
      loadYaml(File(appPubspecPath).readAsStringSync()) as YamlMap;
  final appLock = loadYaml(File(appLockPath).readAsStringSync()) as YamlMap;

  test('AC1: flutter_app override == root harness constraint', () {
    final root = memoryConstraint(rootPubspec, 'dependencies');
    final override = memoryConstraint(appPubspec, 'dependency_overrides');
    expect(
      override,
      root,
      reason:
          'flutter_app compiles the harness core through `path: ../`, so '
          'its dependency_overrides entry for flutter_agent_memory must '
          'match the root pubspec.yaml constraint exactly. Bump BOTH (and '
          'regenerate flutter_app/pubspec.lock) in the same PR — leaving '
          'the app override behind compiles the harness sources against '
          'the old package and reds every flutter_app CI lane '
          '(cli_visual, web, office add-in, android apk, browser ext '
          '--with-app).',
    );
  });

  test('AC2: committed flutter_app lockfile satisfies the constraint', () {
    final constraint = memoryConstraint(appPubspec, 'dependency_overrides');
    final floor = parseConstraint(constraint);
    final packages = appLock['packages'] as YamlMap;
    expect(
      packages.containsKey('flutter_agent_memory'),
      isTrue,
      reason:
          'flutter_app/pubspec.lock has no flutter_agent_memory entry — '
          'regenerate the lockfile (cd flutter_app && flutter pub get) and '
          'commit it.',
    );
    final entry = packages['flutter_agent_memory'] as YamlMap;
    final locked = Version.parse(entry['version'].toString());
    expect(
      locked >= floor,
      isTrue,
      reason:
          'flutter_app/pubspec.lock pins flutter_agent_memory '
          '$locked, which predates the `$constraint` surface the harness '
          'sources compile against. Regenerate the lockfile '
          '(cd flutter_app && flutter pub get) and commit it — CI '
          'resolves against the committed lockfile (gh-1265) and '
          'fail-fasts on a skew (gh-2126).',
    );
  });
}

class Version implements Comparable<Version> {
  const Version(this.major, this.minor, this.patch);

  factory Version.parse(String text) {
    final parts = text.split('.');
    assert(parts.length == 3, 'expected major.minor.patch, got $text');
    return Version(
      int.parse(parts[0]),
      int.parse(parts[1]),
      int.parse(parts[2]),
    );
  }

  final int major;
  final int minor;
  final int patch;

  @override
  int compareTo(Version other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    return patch.compareTo(other.patch);
  }

  bool operator >=(Version other) => compareTo(other) >= 0;

  @override
  String toString() => '$major.$minor.$patch';
}
