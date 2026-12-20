---
type: fix
scope: release
issue: 2807
---

- fix(release): reseed the stale app size-budget floors the jsr 0.4.213
  three.js bump left behind — v1.0.899's mac zip gate red on
  `jsr_three_native.js 898758 -> 1029324` / `jsr_three_web.js 859983 ->
  990622` (+14.5%/+15.2%, past the +5% budget) because only the extension
  floor had been reseeded, so build-macos run 50646681873 failed, the
  train published without the macOS app set, and the gh-2718 gate red
  fail-closed. `fa-macos-x64.tsv` is the gate's byte-exact `--reseed`
  output for the failing run's authoritative manifest table (run
  50646681873); `fa-macos-arm64.tsv` and `fa-ios.tsv` bump the
  jsr-verified rows (pub 0.4.213 byte sizes, incl. the iOS-shipped
  `test/assets/jsr_three_web.js` copy) on their last-known-good floors.
  Floor pin travels: `ci_2337` superseded by
  `ci_2807_macos_size_floor_test.dart` (two-way pin + a regression pin
  asserting the pre-reseed floors red on the v1.0.899 shape).
