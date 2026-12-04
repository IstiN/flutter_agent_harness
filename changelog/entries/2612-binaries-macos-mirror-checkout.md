---
type: fix
scope: ci
issue: 2612
---

- fix(ci): the release-train `binaries` macOS legs no longer stall to their
  45-minute ceiling in checkout (gh-2612) — the v1.0.828 train red'd when
  BOTH self-hosted macos-m5 legs sat in the raw actions/checkout's
  un-guarded full-history `git fetch` for ~44m40s (run 47270068196: x64 on
  fa-m5-1, arm64 on fa-m5-2) until `timeout-minutes: 45` cancelled them,
  and the missing `fa-macos-*.tar.gz` assets fail-closed the train
  (`Sign release checksums` died at the gh-1832 required-assets gate,
  `Advance vpinned marker` at `pin_release.sh`'s provenance gate; v1.0.828
  stayed a draft). This is the gh-1644/gh-2453 flaky-link class already
  banned for the fa-m5 pool in build-macos.yml (desktop matrix +
  build-macos-cli) and build-mobile.yml (iOS legs) — the ci.yml job was
  simply left on the raw fragile path. The macOS legs now update the
  persistent local git mirrors first (bootstrapped
  `scripts/update_git_mirror.sh`) and check out mirror-seeded blobless
  FULL with the stall guard (a wedged transfer aborts in ~60s) + 3 bounded
  attempts per network phase + the gh-1600 stale-workspace semantics; the
  hosted windows/linux legs keep the raw checkout, now gated
  `matrix.os != 'macos'`. Pinned by
  `test/ci_2612_binaries_macos_mirror_checkout_guard_test.dart`.
