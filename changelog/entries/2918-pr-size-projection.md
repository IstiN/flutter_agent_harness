---
type: fix
scope: ci
issue: 2918
---

- fix(ci): pre-merge CI now computes the macOS/iOS size budgets before the
  merge — `scripts/size_project_pr.py` projects each committed floor
  (`fa-macos-arm64`, `fa-macos-x64`, `fa-ios`) from the PR's changed
  declared assets and gates the projection with the real
  `size_manifest.py check` (+5% per-line, NEW-line share, first-party
  TOTAL). New path-triggered `app-size-projection` ci.yml leg (quality-gate
  platform class) kills the v1.0.937 repeat: PR #2898 merged green with
  `smart_turn_v3.onnx` (8,679,182 B) and the tag train red on both arches
  (`TOTAL-1P +7.5%`/`+7.1%`, ci-red #2910).
- fix(ci): reseeded the macOS/iOS floors over the projected shape (one
  NEW row + TOTAL per family) so the next release train gates green, and
  the macOS/iOS floor pins travel with the reseed (gh-2817/gh-2815
  patterns).
- feat(ci): the macOS compile proof (ci.yml `build-macos` debug leg,
  `flutter build macos --debug`) stays path-triggered and blocking, now
  pinned by `test/ci_2918_pr_size_projection_test.dart` together with the
  projection wiring, mapping units, reseed byte-exactness and the
  v1.0.937 RED guard.
