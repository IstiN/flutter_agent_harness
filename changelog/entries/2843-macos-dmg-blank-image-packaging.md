---
type: fix
scope: ci
issue: 2843
---

- fix(ci): macOS DMG packaging no longer uses `hdiutil create -srcfolder`
  (gh-2843 / gh-2841). The `-srcfolder` code path attaches the fresh
  image and then must detach it, and that detach stalls on the shared
  fa-m5 host's CoreSimulator ("Simulators are still shutting down") for
  ~54 s before failing with `Resource busy` — every packaging attempt in
  the daily-publish cli leg (runs 52061793651/52062418864) and in the
  v1.0.914 train (run 52036945457) died that way in 15-20 ms with a
  clean `hdiutil info` table, no stale `/Volumes/Fa…` mount, no leaked
  helper and 89-94 GiB free. Both create sites (sandboxed "Package as
  DMG" and "Build and package no-sandbox release") now build the image
  in pieces instead: a blank sized APFS image (`hdiutil create -size`,
  proven to work in ~1 s on the same host — it never attaches) →
  `hdiutil attach -nobrowse -mountpoint <workspace dir>` → `ditto` the
  staging folder in → bounded `hdiutil detach` loop (kills only a
  `diskimages-helper` that holds THIS image's backing path, then
  `diskutil unmount force` as a last resort) → `hdiutil convert
  -format UDZO`. The retry loop, stale-detach tier, leaked-helper kill
  and machine-state dump of gh-2827/gh-2838 stay. Packaging contract
  (volnames, staging copy of `Fa.app` + /Applications link, UDZO
  convert, output names) is unchanged; pinned by the gh-2843 ACs in
  `test/build_macos_dmg_resource_busy_guard_test.dart`.
