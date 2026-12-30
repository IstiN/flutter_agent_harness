---
type: fix
scope: cli
---

- fix(cli): the headless background-job drain honors the full
  `headless.shellJobDrainMs` wall-clock ceiling (default 30m) on real OS
  timers — an early `Future.delayed` wake 1–25 ms before a
  `headless.shellJobQuietMs` boundary no longer spins the loop through
  its round budget and detaches a healthy in-flight job at the 5m/10m
  mark (gh-2863 runs 52728062359 / 52739994085) while most of the
  ceiling remains (gh-2869).
- fix(cli): boundary arrival is monotonic-forward and coherent — a wake
  within `headlessDrainEarlyWakeToleranceMs` (25 ms) counts its boundary
  reached (the steering bucket consumes on cadence); a larger undershoot
  re-sleeps the remaining delta without burning reaction budget; a
  wake with zero clock progress (a broken synthetic clock) fails fast
  with a `StateError` diagnostic instead of hanging.
- fix(cli): the loop's only iteration bound is now a defensive
  reaction-turn safety cap (`headlessDrainReactionCap = 64`) counted in
  ACTUAL reaction runs (settle or steered-liveness turns) — raw timer
  wakes, early OS wakes, and probe-suppressed crossings cost zero; the
  wall-clock deadline stays the primary bound. The detach line names
  the real cause: `drain ceiling (<ms> ms)` vs
  `reaction cap (64 reactions)` (the old `round cap (10 rounds)`
  clause is retired; the drain-entry notice no longer promises a
  round-cap fallback).
- test(cli): jitter-injecting fake-clock reproducers (IT-1, IT-4),
  high-crossing (30m/1m, 21 notices + helper settles) and
  probe-suppressed (>10 windows) drains, pure boundary/tolerance/cap
  unit tests, and a real-timer `AgentCli.runHeadless` E2E (~900ms job at
  a 150ms cadence, zero detached lines).
