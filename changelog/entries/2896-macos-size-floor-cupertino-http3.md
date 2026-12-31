---
type: fix
scope: ci
issue: 2896
---

- fix(ci): reseed the macOS size floors for the cupertino-http-3 shape —
  the gh-2875 dependency refresh (cupertino_http ^2.0.2 → ^3.3.0, the
  release-blocking iOS TestFlight SIGABRT fix; sqlite3 ^3.5.1 →
  ^3.9.5; Tier-1 batch + App AOT growth) shipped native-assets
  frameworks past the committed v1.0.917 floors, so the #1096
  size-manifest ratchet (+5% per line / first-party TOTAL) failed the
  "Size manifest + budget gate (mac zip)" step of the v1.0.932
  build-macos leg (run 52933052403: x64 `App` 30776256 → 32316000
  (+5.0%) + `cupertino_http` 104208 → 142064 (+36.3%); arm64 `sqlite3`
  1671040 → 1789568 (+7.1%)); the macOS app set never landed on the
  already-published release and the pre-stage wait + gh-2718 release
  gates red'd (gh-2042: never hand-attach — the next tag train re-ships
  the set). Applied the ratchet's documented intentional-growth escape
  hatch — a `size_manifest.py check --reseed` equivalent against the
  failing run's gate-printed manifests — rewriting
  `scripts/size_budget/fa-macos-arm64.tsv` (62 rows + TOTAL
  116293892) and `fa-macos-x64.tsv` (61 rows + TOTAL 123267041); the
  #1096 size diet stays pinned (no wasm/interpreter rows, regrowth
  still fails as a NEW line) and the +5% ratchet stays fully armed for
  future unintended growth. `test/ci_2817_macos_size_floor_test.dart`
  travels with the floor (gh-2846 precedent): the byte-exact pin and
  the gate-green fixtures now assert the v1.0.932 shape, with the
  gh-2896 breaches as the pre-recorded RED prediction.
