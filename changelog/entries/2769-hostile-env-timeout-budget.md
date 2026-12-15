---
type: fix
scope: ci
issue: 2769
---

- fix(ci): the `hostile-env` leg budget clears the leg's measured wall
  (gh-2769). The v1.0.881 tag run (49451824971) red'd the release gate:
  `Hostile ambient env` was killed by its own `timeout-minutes: 15` at
  15m11s mid-suite with every completed test GREEN — the full
  non-integration suite measured 13m15s–13m19s on the very same commit
  (runs 49408912138 / 494761525), only ~11% headroom, and the tag
  fan-out's checkout/pub-get/LFS variance tipped past the wall. The
  Quality gate followed (`a leg is cancelled (hostile-env)` — the leg is
  a PACKAGE leg), the publish chain was skipped, and the vpinned advance
  correctly refused an unsigned release (`E_PIN_PROVENANCE_MISSING`).
  The budget is now 25 (~1.9x the wall, gh-1778 doctrine band) and the
  watchdog keeps `hostile-env` in `needs` so a kill landing after the
  scan still gets its one-shot retrigger (the gh-2389 invariant, same
  hole gh-2455/gh-2538 closed for their legs). Guard:
  `test/ci_2769_hostile_env_timeout_guard_test.dart`.
