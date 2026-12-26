---
type: fix
scope: ci
issue: 2827
---

- fix(ci): detach stale DMG mounts and retry `hdiutil create` on the
  fa-m5 pool (gh-2827). Six consecutive macOS packaging attempts
  (runs 51716821153 / 51731494099 / 51737871039, 2026-12-25) died in
  ≤14 ms at `hdiutil create -srcfolder` with "Resource busy": create
  ATTACHES the sized image to copy the staging folder in, and that
  attach fails with EBUSY when the host already holds the resource — a
  stale "Fa <version>" volume left mounted by an interrupted prior
  create (a leg timeout TERMs the runner mid-copy and orphans
  diskimages-helper). The fa-m5 pool is ONE persistent Mac under one
  user hosting three runner registrations, so the state survives
  between jobs: the failure persisted across two different version
  strings and a ≥4 h window with no repo run in between. Both create
  sites (sandboxed "Package as DMG" + the no-sandbox packaging step,
  cwd flutter_app/) now (1) detach stale `/Volumes/Fa …` mounts BEFORE
  the first attempt — covering both volname variants, old versions and
  `" 1"`-suffixed duplicate mounts, (2) wrap create in the same bounded
  retry idiom the codesign block in the same step already uses
  (5 attempts, linear backoff), and (3) dump `df`/`mount`/`hdiutil
  info` plus the workspace DMG files on final failure so any further
  recurrence is explainable from the log alone. Packaging contract
  (volnames, `-ov` UDRW staging create, `cp -R` staging, UDZO convert,
  output names) is unchanged; pinned by
  `test/build_macos_dmg_resource_busy_guard_test.dart`.
