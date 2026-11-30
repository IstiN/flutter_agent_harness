---
type: fix
scope: ci
issue: 2538
---

- fix(ci): the watchdog now trips on a job that died BEFORE its first
  step report (gh-2538) — the v1.0.804 tag run's `Build iOS (debug,
  unsigned)` lost its self-hosted runner `fa-m5-3` 10 minutes in and
  concluded `failure` with a ZERO-length steps array and no log blob
  (run 46300261254, job 141464338833). The gh-2290/gh-2358 signature
  only matched a mid-flight cut STEP (`cancelled`/`null`), so the
  watchdog scanned the same jobs JSON, tripped false, never dispatched
  the fresh-allocation retrigger, and the release train sat red
  (quality gate → no SHA256SUMS → `E_PIN_PROVENANCE_MISSING`, vpinned
  marker stuck). A `failure` conclusion over zero steps is now a kill
  shape; `cancelled` + zero steps stays a never-started queued job and
  never trips. The self-hosted build legs (`build-ios`, `build-macos`)
  now ride in the watchdog `needs` too (the gh-2455 producer rule): a
  death landing in the tail of the gate window settles after the scan
  and never got its one-shot retrigger — v1.0.804 only escaped that
  timing because the gate is slower than the builds. On the tag/dispatch
  arms the legs always run, so the ride-along is the point; on the PR
  arm they run only for app/shared-classified diffs (release-pending
  stays `true` off the schedule arm; dedupe is false off release), so
  only those PRs pay the build wait in the watchdog `needs` —
  scripts/docs-only PRs see them skipped. Pinned by
  `scripts/watchdog_trip_selftest.sh`
  AC4* and `test/ci_watchdog_tag_retrigger_guard_test.dart` (gh-2538
  tests + the needs pin); verified against the real v1.0.801/803/804
  jobs documents.
