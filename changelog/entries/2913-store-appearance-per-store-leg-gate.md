---
type: fix
scope: ci
issue: 2913
---

- fix(ci): the deferred store-appearance check resolves the day's leg state
  per store instead of trusting the daily-publish run-level conclusion —
  the pipeline green-skips uploads while the run still concludes `success`
  (gh-2830 plan gate, #159 quiet main; the gh-2872/gh-2914 fail-closed
  family), so a run-level gate filed false-premise absence stubs for stores
  whose own leg never submitted. The check now reads the day's run's job
  list (`gh run view --json jobs`, covered by the workflow's existing
  `actions: read`), maps each `Leg:` job to its store, and arms the
  absence premise per store — fail-closed (review, gh-2913): only a
  `success` own conclusion keeps the premise; `skipped` / `failure` /
  `cancelled` / `timed_out` own conclusions report only (the leg's own
  [daily-publish] stub owns that signal, gh-1041 thread 7); an unreadable
  job list falls back to the coarse run-level verdict and a loud jobs-read
  failure aborts the lifecycle (plan nothing, run red) instead of guessing.
  Composes with gh-2912's dispatch guard and gh-2914's `publish_blocked`
  pause: a designed pause or a no-op day writes nothing for any store, a
  partial-skip day suppresses only the skipped store's stub, and the run
  only reddens for absences whose store's leg actually submitted.
