---
type: feat
scope: agent
issue: 2632
---

- feat(agent): fa prints ONE grep-able token-usage line at every run exit
  — `token usage: requests=N input=X inputCached=Y output=Z compactions=K
  duration=D` — on the diagnostics channel (stderr on headless hosts;
  stdout stays the pipeable prose stream, issue #774 AC3), so every
  captured leg log carries the leg's token economics without
  session-JSONL archaeology (gh-2632). The pure meter
  (`lib/src/usage/run_usage_line.dart`, `RunUsageMeter` + the
  `tokenUsageLine` builder) counts every finished assistant turn and sums
  ONLY provider-reported usage (the same all-zero-means-unreported rule
  the usage-chain scanner applies): a provider that reports nothing
  prints `input=unknown inputCached=unknown output=unknown` — never
  zeros-as-data — while `requests` / `compactions` / `duration` stay
  real counts. `input` is the uncached prompt tokens, `inputCached` the
  cache-read split; `compactions` bumps exactly where the
  `compacted:` / `auto-compacted:` / `compacted at exit:` marker renders
  (failed, no-op and local-trim passes print no marker and never count);
  `duration` reuses `formatPassDuration` (`4h12m` / `2m05s` / `45.0s`).
  Printed on headless `-p` exit (success, provider error, and the
  CancelToken abort path alike — the runHeadless finally), line-mode REPL
  exit and wire-serve session close (both via `teardownAfterRepl`); TUI
  keeps the diagnostics channel clean with the line in fa.log
  (gh-1292 pattern). The meter is leg-scoped — `/sessions` switches
  reset the per-session accumulator but not the run's totals. The line
  aggregates the WHOLE run: task children's assistant turns fold into
  the same meter through the executor's billing path
  (`TaskExecutor.onChildTurnUsage` → `SubagentServices` → the CLI's
  meter), with the raw uncached/cache-read/output split the subagent
  registry row folds away. Documented as the standard leg-economics
  record in `docs/bench.md` (AC6). Pinned
  by `test/usage/run_usage_line_test.dart` (pure meter/line),
  `test/task/child_usage_sink_test.dart` (child-turn sink: full split,
  multi-turn, unreported turns, null-manager) and
  `test/cli/agent_cli_run_usage_test.dart` (AC1 exact reported sums,
  AC2 abort partials, AC3 no-usage unknowns, AC4 exit-pass counter, AC5
  stable single-line prefix, line-mode REPL exit, task-child fold into
  the printed line).
