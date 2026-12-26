---
type: fix
scope: ci
issue: 2838
---

- fix(ci): second busy tier + process-table diagnostics for
  `hdiutil create` on the fa-m5 pool (gh-2838). The gh-2827 stale
  detach proved insufficient: every build-macos run since
  2026-12-25 03:25 UTC (v1.0.908–v1.0.913, main publish legs —
  10 packaging attempts in run 51996893443 alone) died in ≤18 ms with
  "Resource busy" while the mandated machine dump showed a HEALTHY
  image table — no `/Volumes/Fa…` mount, `hdiutil info` listing only
  6 root-mounted system images with all backing files present, no
  leftover workspace `.dmg`, and the stale-image detach firing 0
  times. The busy holder is invisible to `hdiutil info`: a leaked
  user-owned `diskimages-helper` from an earlier half-failed attach
  still holding the workspace `tmp-fa*.dmg` backing path open, or a
  DiskImages2 daemon wedge. Both create sites (sandboxed "Package as
  DMG" + "Build and package no-sandbox release") now (1) kill leaked
  helpers between retries — `pkill -9 -u "$USER" -f
  "diskimages-helper.*$PWD"`, scoped to THIS runner registration's
  workspace (one job at a time per registration → provably
  sibling-safe on the shared pool) with the user pin keeping
  root-owned system helpers untouched, (2) add the process table to
  the final dump so the invisible-to-info holder is explainable from
  the log alone, and (3) on exhausted retries emit an explicit
  `::error::` telling the host owner to restart the fa-m5 Mac and
  re-run — the daemon-wedge variant is not clearable from inside a
  job, and the mac-less release is delivered by the next healthy
  train (gh-2042: never hand-attach). Packaging contract unchanged;
  pinned by the gh-2838 ACs in
  `test/build_macos_dmg_resource_busy_guard_test.dart`.
