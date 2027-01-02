---
type: fix
scope: ci
issue: 2910
---

- fix(ci): reseed the macOS size floors for the smart-turn-onx shape —
  the gh-2897 voice smart-turn endpointing feature shipped the Smart
  Turn v3.2 ONNX scorer asset (`flutter_app/assets/models/
  smart_turn_v3.onnx`, 8679182 bytes, bundled via
  `flutter_app/pubspec.yaml`) in the tag commit that cut v1.0.937, so
  the #1096 size-manifest ratchet (+5% per line / first-party TOTAL)
  failed the "Size manifest + budget gate (mac zip)" step on BOTH
  arches of the dispatched build-macos producer (run 53058029330, off
  CI run 53051985509: arm64 `TOTAL-1P +7.5% 116293892 → 125055694`,
  x64 `TOTAL-1P +7.1% 123267041 → 132014685`, plus the same
  `NEW smart_turn_v3.onnx 8679182` line both arches — the 8.68 MB NEW
  row alone is ~7.5% of the v1.0.932 first-party TOTAL); the macOS app
  set never landed and the sign/vpinned gates correctly refused a
  partial release. Applied the ratchet's documented intentional-growth
  escape hatch — a real `size_manifest.py check <fixture> --reseed`
  against the failing run's gate-printed manifests, rewriting
  `scripts/size_budget/fa-macos-arm64.tsv` (63 rows + TOTAL 125055694)
  and `fa-macos-x64.tsv` (62 rows + TOTAL 132014685); every other row
  delta stayed far inside the +5% per-line budget (arm64 App +0.26%;
  x64 App +0.20%, OrderedSet +0.02%, flutter_inappwebview_macos
  +0.02%, Fa +0.01%), the #1096 size diet stays pinned (no
  wasm/interpreter rows) and the +5% ratchet stays fully armed.
  CONVERGED WITH gh-2918 (#2919), which landed the same ci-red's
  second fix on main while this PR was in review: the floors now carry
  gh-2918's reseed shape — the v1.0.932 manifest + exactly the
  smart_turn_v3.onnx row, projected by `scripts/size_project_pr.py`
  (TOTAL 124973074 / 131946223; build drift like the App row's
  +82,620 B stays OUT of the floor and rides gh-2918's delta
  projection instead of silently creeping in). The merge conflict on
  the three floor files resolved in favor of main's stronger AC4
  invariant; this PR's floor values above are the historical record of
  the failing run's table.
  `test/ci_2817_macos_size_floor_test.dart` travels with the floor
  (gh-2846/gh-2896 precedent): the byte-exact pin and the gate-green
  fixtures now assert the gh-2918 shape, with the gh-2910 breaches as
  the pre-recorded RED prediction.
- fix(ci): harden the self-hosted macOS mirror checkouts against a
  live writer in the workspace — run 53051985509's "Build native
  binaries (self-hosted, macos-m5, macos, arm64, tar)" leg died in
  "Checkout repository from local mirrors": an orphan process kept
  writing `flutter_app/build/ios/SourcePackages/checkouts` while the
  gh-1600 prune ran, the workspace re-populated between the prune and
  the clone, all 3 clone attempts failed identically ("destination
  path already exists and is not an empty directory"), and the retry
  loop's bare `rm -rf "$CLONE_TARGET"` then hit the moving directory
  and aborted the step under `set -euo pipefail` before attempt 3
  could run — violating the step's own "log-and-prune, never fail the
  checkout" invariant. ALL FIVE mirror-seeded copies (ci.yml
  `binaries` desktop matrix; build-macos.yml `build-macos-cli` AND
  `build-macos` — the producer that owns the size-budget gate this
  train must pass; build-mobile.yml `build-ios` AND `submit-ios`) now
  tolerate every cleanup rm (`2>/dev/null || true`) and re-check the
  primary path before each clone, falling back to the existing
  `$GITHUB_WORKSPACE.checkout` sidecar when a concurrent writer
  re-populated it (the gh-1600 move-back loop already handles a
  sidecar target); the `build-macos` copy also gained the bounded
  retry loop it lacked (it was a single un-retried clone).
  Guard tests extended RED-first: ci_2612 AC10/AC11, ci_2453 AC9/AC10,
  and the new ci_2910 guard discovers EVERY mirror-seeded checkout by
  pattern across all workflow files (tolerated rms + in-loop fallback
  + gh-1644 stall guard), so a sixth copy added tomorrow is guarded
  from birth.
