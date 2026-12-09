---
type: ci
scope: infra
issue: 2726
---

- ci(release): the macOS build-macos lanes retry the `--config-only` pass
  when the SwiftPM generated-floor bump skips (gh-2726: one skipped bump in
  the v1.0.864 no-sandbox pass floored the generated package at 12.0, the
  gh-1814 min-platform gate failed closed, the whole producer reddened, and
  the train published without the 13-asset macOS app set). The bump is a
  per-invocation flake — a silent `xcodebuild -showBuildSettings` read
  inside `SwiftPackageManager.updateMinimumDeployment` whose failures are
  swallowed (the same job's pass 25 minutes earlier landed 14.0). New
  `scripts/build_macos_config_pass.sh` drives config-only + the gate and
  re-runs the pass ONLY on the gate's generated-floor signature (3 attempts;
  each pass re-rolls the read, the migration early-returns on an
  already-migrated pbxproj); exhausted retries still fail loud through the
  gate — fail-closed preserved. Wired into the build-macos.yml release lane
  and `flutter_app/scripts/build_macos_nosandbox.sh`; behavior pinned by
  test/build_macos_config_pass_retry_test.dart (fixture tree + stubbed
  flutter, no macOS needed).
