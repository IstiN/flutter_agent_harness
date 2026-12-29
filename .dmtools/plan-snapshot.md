# gh-2794 plan — Chrome extension artifacts carry real release and git versions

## Tasks

- [x] **T1 — resolver + UT-1/2/3 (TDD RED→GREEN).** New
  `scripts/ext_release_version.py`: resolves the Chrome `version` (+ `version_name`
  diagnostic) from `--release TAG` (authoritative, strict) or the dev path
  (`git describe --tags --long --dirty` → numeric tag, `.n` when ahead, exact tag
  keeps 3 components; no tags → declared fallback `0.0.0` + reason; dirty+release
  → fail loud; `--describe` injects describe for IO-free UTs; `--published-floor`
  implements E4 honestly; `--json` output). UT suite
  `test/browser_ext/ext_release_version_test.dart` covers the full matrix:
  exact tag, commits-ahead, zero components, four-component max, malformed,
  missing input, integer overflow, dirty describe, determinism, no-secrets scan.
  verify: `dart test test/browser_ext/ext_release_version_test.dart`
- [x] **T2 — REG-2 static wiring test + ci.yml wiring (TDD RED→GREEN).** New
  `test/gh2794_extension_version_wiring_test.dart`: every workflow job that
  attaches `fa-extension.zip` to a RELEASE must invoke
  `build_browser_ext.sh` with `--release-version` wired from the workflow's
  tag (`GITHUB_REF_NAME` / `needs.version.outputs.tag`); PR legs stay on the
  dev path (no tag needed). RED = ci.yml `build-extension` build step has no
  `--release-version`. GREEN = wire `--release-version "${GITHUB_REF_NAME}"`
  into ci.yml build-extension (the ONE producer, gh-2830 REG-14).
  verify: `dart test test/gh2794_extension_version_wiring_test.dart test/gh1847_release_extension_train_test.dart`
- [x] **T3 — IT-1/2 real-build fixtures (TDD RED→GREEN).** New
  `test/browser_ext/ext_release_build_test.dart` (tag `integration`): runs the
  REAL `scripts/build_browser_ext.sh` over temp git fixtures (mini repo:
  real scripts + minimal browser_ext/ + tiny file:// vendor lock — same
  offline trick as cws_compliance_test E1). Asserts: release tag stamps
  `1.0.78` into zip + unpacked manifests byte-identical (AC1/AC2/E5); dev
  describe `v1.0.78-5-g<sha>` → `1.0.78.5` (AC3); exact tag never gains a 4th
  component (E2); rebuild determinism + later commit ≠ same version (E3);
  shallow/no-tags → declared fallback + reason (E1); release build with
  malformed/overflow/dirty input fails before packaging (AC4); guard still
  passes (AC6); metadata byte-scan has no tokens/paths/diff content (E6).
  RED predicted: "unknown option: --release-version" (script lacks it).
  verify: `dart test test/browser_ext/ext_release_build_test.dart --tags integration`
- [x] **T4 — docs (AC8).** `docs/browser-extension.md`: versioning section —
  release artifacts carry the tag, dev builds carry git-derived version;
  unpacked still requires Reload after rebuild; NO browser auto-update
  promise. Build-script step list updated (version-resolution step).
  verify: `grep` docs for the Reload + no-auto-update statements.
- [ ] **T5 — gates.** Default-gate suite for touched areas + node
  `v21_manifest_test.mjs` + `ext_package_guard.py` selftest + a REAL repo
  build (dev path on this checkout → fallback; release path via
  `--release-version v1.0.999` smoke) if vendor/dart tooling permits;
  `check_cws_compliance.py` unchanged-green. Full `dart test` before finish.

## Decisions

- **One producer.** The ticket names build-macos.yml as a second
  extension-producing release path, but gh-2830 REG-14
  (`test/gh1847_release_extension_train_test.dart`) retired it deliberately
  (ONE producer: ci.yml tag-train `build-extension`). We wire the one real
  producer and make REG-2 enforce the RULE (any release-attach job must wire
  the tag) rather than the outdated file list; re-adding a build-extension
  job to build-macos.yml would break the existing REG-14 test by design.
- **Source manifest untouched.** `browser_ext/manifest.json` keeps
  `0.3.0`, dev `key`, `//` comments (v21_manifest_test pins them); the build
  stamps the resolved version into the single staged manifest
  (`build/pack/manifest.json`) that both the ZIP and `build/fa-extension/`
  derive from — one artifact truth (AC2/E5), no second maintained version.
- **`version_name` diagnostics ride in every build** (second tier): full tag
  on release, full describe (or fallback reason) on dev — manifest-permitted
  diagnostic, display-only, no update-semantics change.
- **Dirty tree + release input = fail loud** (supply-chain reading: a
  release version claims source identity); dirty dev builds proceed with the
  dirty marker in `version_name` only.
- **E4 honest:** resolver accepts `--published-floor N`; no store API source
  exists, so nothing wires the floor today — comparison exists, tested, and
  never fabricates success.

## Open questions

- None blocking. (E2E-1 release-artifact proof and E2E-2 Chrome for Testing
  display check are post-merge / CI-leg items — browser-ext.yml drives real
  Chrome; noted for the completion report.)
