---
type: fix
scope: ci
issue: 2777
---

- fix(ci): the shard duration-budget gate scopes its `did not run` check
  to the invocation's own shards (gh-2777). CI run 49784021566 red'd the
  `pty-coverage-gate` leg and auto-filed issue #2777 with EMPTY breach
  tables: no shard breached anything — the pty gate's blanket
  `budgeted shard did not run` check read the ONE shared budgets file,
  which (on the gh-2773 branch under validation) also carried the
  hostile-env leg's `hostile-0..3` entries, and failed 4x on shards the
  pty leg never runs. `check_shard_durations.py` now takes `--expect
  ID[,ID...]`; the pty invocation passes `--expect 0,1,2` and the
  no-flag default keeps the blanket check for single-leg callers
  (selftest AC8-AC10 in `scripts/duration_budget_selftest.sh`; workflow
  pin `test/ci_2777_shard_budget_scope_guard_test.dart` — every gate
  invocation must scope `--expect` and the union of expectations must
  equal the budgets file exactly, so a budget nobody owns can no longer
  sneak past the ratchet). The same PR tightens the pty budgets from
  real post-FA_BIN artifacts (run 49784021566: walls 84.6/117.3/90.5 s
  via `--update-budgets`, hand-padded x1.2 to 101.5/140.8/108.6 s — the
  law's 15-20% headroom, 2.6-4.1x under the 420 s seed).
