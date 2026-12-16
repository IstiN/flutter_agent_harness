---
type: fix
scope: ci
issue: 2773
---

- fix(ci): the `Hostile ambient env` leg runs SHARDED, not on a growing
  fixed timeout (gh-2773). The leg re-ran the entire non-integration
  suite (`dart test --exclude-tags integration`, 17,358 tests as of
  PR #2770) in one unsharded `ubuntu-latest` job, so its wall grew
  monotonically with the suite and gh-2769's emergency 15 → 25 budget
  bump was palliative — the next cap hit was a matter of time. The leg
  now follows the proven test-core template: `hostile-shards` (matrix
  0..3, `ubuntu-24.04-arm`, the poisoned ambient env verbatim on every
  shard) selects files through the SAME weekly-rebalanced manifest
  (`scripts/test_shards.json` + `shard_files.py` runtime bin-pack, so a
  new test file lands in exactly one shard with no list maintenance),
  wraps the run in the #2331 `load_drop_retry.sh` heal, and the
  `hostile-env` fan-in keeps the ONE required check context (name and
  job id unchanged — quality-gate and watchdog wiring untouched),
  failing the leg loudly when any shard is not green and green-skipping
  out-of-scope diffs in seconds. Per-shard budget is the derived,
  documented 20 (test-core's degraded-cache doctrine number for the
  same suite, minus hostile's coverage tax) — the interim 25 is gone;
  the leg's wall now scales with shard count, not suite size. REG-1
  teeth: the fan-in runs `check_shard_durations.py --shard-prefix
  hostile-` over the four shard reports (budgets `hostile-0..3` seeded
  at 630 s in `scripts/test_shard_budgets.json`, down-only ratchet, a
  breach auto-files the `duration-budget-hostile` issue even when every
  test is green) and `assert_shard_manifest.py --exclude-tag
  integration` re-proves union-equality with the old single-job
  enumeration, zero overlap, no integration leak. Guards:
  `test/ci_2773_hostile_env_shard_guard_test.dart`,
  `test/ci_2773_hostile_shard_manifest_test.dart`,
  `test/ci_2773_hostile_classifier_fastpass_test.dart`; the gh-2769
  guard evolves to the new structure (not deleted).
