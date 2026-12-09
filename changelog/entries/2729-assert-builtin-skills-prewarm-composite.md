---
type: ci
scope: infra
issue: 2729
---

- ci(release): the assert-builtin-skills gate prewarms the sqlite3
  native-assets hook cache through the shared composite instead of the
  legacy 3-attempt script (gh-2729: a ~8.3-minute GitHub release-download
  brownout exhausted the legacy budget — 3 attempts × 60s ≈ 3.5 min — in
  BOTH v1.0.865 desktop build jobs at the gate, the dispatched producer
  died before any build minute was spent, and the train published without
  the 13-asset macOS app set; the gh-2718 gate red'd loudly per contract).
  The gate was the last CI caller riding the retired budget that gh-2105
  already documented as below the measured storm class. The composite
  (8 attempts, exponential backoff ± jitter ≈ 10-minute window,
  status-gated, sha256-verified into the hook's own reuse cache) is the
  contract every other CI leg already rides; best-effort inside it keeps
  the gate's fail-closed shape — the verify run still executes the hook,
  so a cache miss after the full budget reds the leg exactly as before.
  The legacy `sqlite3_hook_prewarm.dart` keeps ZERO CI callers and
  survives as a standalone, unit-tested fetcher. Wiring pinned by
  test/ci_sqlite3_hook_prewarm_guard_test.dart AC3/AC7 (guard flipped
  first — RED — then the action: GREEN).
