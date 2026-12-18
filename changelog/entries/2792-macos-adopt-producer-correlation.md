---
type: fix
scope: release
issue: 2792
---

- fix(release): correlate the macos-app adopt-watch by producer tag. The
  daily build-macos pre-stager is dispatched on `main` and derives
  latest-tag+1 itself, so with overlapping tag trains the ref-blind
  adopt-watch could spend its whole bounded window on a producer that
  would never deliver to this train's tag (gh-2792, run 4996821771: train
  v1.0.890 watched the daily child build v1.0.891 for 155 of its 200
  minutes, then dispatched into a remainder no ~160-min fa-m5 child fits —
  the release published without the macOS app set and the gate redded).
  `release_macos_app_assets.sh` now reads each candidate's derived tag
  from its `Derive version` job log (`Using manual version: vX` /
  `Previous tag: … → auto-increment to vX`): only a producer deriving this
  tag is adopt-watched; a foreign or dead producer (failed version job)
  stops blocking the dispatch immediately; an undetermined one (log not
  yet observable) keeps a bounded grace (`FA_ADOPT_UNKNOWN_MAX_POLS`,
  default 8 polls). The macos-app bound moves 200 → 360 with #351 sizing
  (own-child server-side worst 335m + margin; realistic foreign-remainder
  + own-child ≈ 320m). The gh-2718 contract's selftest is now wired into
  the static gates (it was referenced in comments but never executed in
  CI) with new ACs: foreign-producer poll-1 dispatch, ours-producer
  adoption preserved, undetermined grace, dead producer.
