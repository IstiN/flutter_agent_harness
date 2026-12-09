# gh-2726 — plan: retry the macOS config pass when the SPM floor bump skips

Root cause: flutter_tools' best-effort `xcodebuild -showBuildSettings`
generated-floor bump (SwiftPackageManager.updateMinimumDeployment) skips
per-invocation (timeout swallowed → no bump → generated package stays at
12.0). One skip in the no-sandbox lane's config pass (run 48319134389)
failed the gh-1814 gate, reddened the whole build-macos producer, and the
v1.0.864 train published without the macOS app set. Fix = the gate's own
remediation: re-run the config pass, bounded, still fail-closed.

## Tasks

- [ ] T1 RED — behavioral retry test `test/build_macos_config_pass_retry_test.dart`
  (fixture tree + stubbed `flutter` on PATH): (A) bump skips once then lands →
  wrapper exits 0, exactly 2 config passes; (B) bump never lands → exits
  non-zero after N passes, loud gate error last; (C) non-floor gate failure →
  exits non-zero on the FIRST pass (no retry); (D) bump lands first try →
  single pass. Plus wrapper-content assertions (invokes
  `flutter build macos --config-only`, invokes
  `scripts/assert_macos_min_platform.sh` with the app min, retry bounded).
  verify: `dart test test/build_macos_config_pass_retry_test.dart` — FAILS
  (wrapper script does not exist yet).
- [ ] T2 GREEN — `scripts/build_macos_config_pass.sh` (+x, shebang): drives
  config-only + gate, retries ONLY on the generated-floor signature
  (`floor .* is below the app floor`), default 3 attempts, exhausted → gate
  re-run + exit 1. verify: T1 suite green; `bash -n` clean.
- [ ] T3 wire lane 1 — `.github/workflows/build-macos.yml` "Build macOS
  release" step: replace the bare `flutter build macos --config-only` +
  gate lines with the wrapper call; keep sqlite3-prewarm position. verify:
  updated AC2 in test/build_macos_spm_lane_guard_test.dart green.
- [ ] T4 wire lane 2 — `flutter_app/scripts/build_macos_nosandbox.sh`:
  replace its config-only + gate lines with the wrapper call. verify: updated
  "Consume" test in test/ci_macos_nosandbox_entitlements_guard_test.dart
  green.
- [ ] T5 full suite + static gates. verify: `dart test` green (deterministic
  set), `dart analyze` clean, `bash scripts/ci_fast_gate.sh --dry-run` clean.

## Decisions

- Retry ONLY on the generated-floor signature; any other gate failure is a
  real drift and exits immediately (no blind retry).
- Default attempts: 3 (observed skip rate ≈ 1/6 passes → residual miss ≈ 0.3%;
  worst-case added latency ≈ 2 extra config passes ≈ +7 min, inside the lane
  budget).
- No flutter_tools patch, no app-floor change (runner SDK external; 14.0
  required by the inappwebview product).
- The wrapper passes the gate REPO_ROOT absolutely (script-dir derived) so
  cwd assumptions match both call sites (cwd=flutter_app).

## Open questions

- Full-build internal bump skip (Xcode literal error mid-build): different
  signature, never observed (daily lane + today's lane 1 full build green);
  out of scope for this fix — the gate covers the config stage where the
  failure was observed.
