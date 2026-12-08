---
type: ci
scope: flutter-app
issue: 2712
---

- ci(tests): the AC5 session-search budget gate measures steady state instead
  of a single cold run — 10x untimed JIT warm-up, median of 5 timed runs per
  attempt, gated on the min of 3 attempt medians (the wrap gate's PR #1785
  rule) with scripted-clock pins for contention and genuine regression.
  The single-shot gate red'd the v1.0.859 tag train twice at the same SHA
  (21.6ms / 24.8ms vs the 16ms budget) while the steady state sits ~4-8x
  under budget.
