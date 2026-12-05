---
type: ci
scope: goldens
issue: 2642
---

- ci(goldens): the label-triggered macOS golden workflow now verifies committed
  baselines before re-capturing and automatically commits changed macOS PNGs
  back to same-repo PR branches as `ai.teammate`. The `[golden-regen]` commit
  tag prevents regen loops without suppressing other CI, fork pushes are
  blocked, and the legacy `ci.yml` pixel comparison is informational rather
  than a blocking merge gate; Linux stays out of golden comparisons.
- ci(goldens): `ci.yml` auto-arms the `golden-regen` label for same-repo PRs
  whose validated diff touches app/shared paths (fork PRs keep the manual
  opt-in), restoring automatic PR-time drift repair; the arm is drift-driven,
  not one-shot — a failed informational comparison on any validated head
  removes and re-adds the label, re-running the repair on exactly that head
  (the `[golden-regen]` loop guard keeps re-arms loop-free); a red verify
  whose re-capture is byte-identical now emits a `::warning::` and uploads
  the failure diffs instead of ending silently green.
