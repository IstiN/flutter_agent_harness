# gh-2892 — plan (plan mode, sp 3)

## Tasks

- [x] **T1 — policy core** (`lib/src/cli/headless_config.dart`, pure):
  `defaultCompactOnExitMinWindowRatio = 0.20`, `defaultCompactOnExitTimeoutSeconds = 45`;
  `compactOnExitFloorReached(..., {int tokenFloor = compactOnExitMinTokens})`;
  `compactOnExitSkipReason` gains `explicitSessionTarget = true`,
  `compactOnExitAlways = false`, `contextWindowTokens` (null/≤0 → flat floor, E4),
  `minWindowRatio = default…`, `learnedMessageCap`, `learnedMessageCapMargin = 16`
  (bypasses the ratio floor via the gh-1680 `messageCapTriggerReached` rule);
  new skip reasons `'ephemeral print run (no --session/--continue)'` and
  `'below window ratio floor (P% < R%)'`; `HeadlessConfig` fields
  `compactOnExitMinWindowRatio` / `compactOnExitTimeoutSeconds` +
  strict `fromYaml` validation (ratio num in [0,1]; timeout int ≥ 1) +
  `toYaml` round-trip; `resolveCompactOnExit({flag, env, config})` + env
  twin parser + `withCompactOnExitPrecedence` carrying `compactOnExitAlways`.
  verify: `dart test test/cli/headless_config_test.dart` — new UT-2/UT-3 truth
  table + validation green; legacy gh-2507 cases byte-identical.
- [x] **T2 — CLI surface** (`lib/src/cli/cli_args.dart`, `lib/src/cli/cli_config.dart`,
  `bin/fah_runapp.dart`): `CliArgs.compactOnExit` (`bool?`),
  `--compact-on-exit` / `--no-compact-on-exit` boolean flags;
  `compactOnExitFromEnv` (malformed → `ConfigException` naming the var, E1);
  composition root passes
  `headless: saved.headless.withCompactOnExitPrecedence(flag: parsed.compactOnExit, env: Platform.environment)`.
  verify: `dart test test/cli/cli_args_test.dart test/cli/cli_config_test.dart`
  (UT-1 precedence + E1 malformed + AC5 out-of-range rejections).
- [x] **T3 — help text** (`lib/src/cli/cli_help.dart`): document
  `--[no-]compact-on-exit` and `FA_COMPACT_ON_EXIT`.
  verify: `dart test test/cli/cli_help_test.dart` (UT-4).
- [ ] **T4 — exit pass wiring** (`lib/src/cli/agent_cli_exit_compaction.dart`,
  `lib/src/cli/agent_cli_compaction.dart`): `runAutoCompact(…, {Duration? attemptBudgetOverride})`
  pass-through (null → legacy 300s); the exit pass passes
  `min(judgeBudget, compactOnExitTimeoutSeconds)` and the full gate inputs
  (session intent from `config.sessionName != null || config.resume`, window,
  learned cap via `modelCaps.learnedCapFor`).
  verify: `dart test test/cli/agent_cli_exit_compaction_test.dart` (IT-1
  136k/700k skip vs 160k/700k fold; IT-2 hanging smol + 1s budget → bounded
  cancel, raw session, exit 0; ephemeral-run IT).
- [ ] **T5 — REG-1 + E2E-1**: update existing gh-2507 tests that rely on tiny
  synthetic transcripts to `compactOnExitMinWindowRatio: 0.0` (ticket-sanctioned);
  `test/integration/headless_exit_compaction_e2e_test.dart` via `spawnFa` +
  `MockLlmServer` (22 tool turns; `--no-compact-on-exit` / `FA_COMPACT_ON_EXIT=0`
  → `chatCalls` unchanged, raw session; counterfactual folds).
  verify: full `dart test` green (unit), integration file with
  `--tags integration` locally.
- [ ] **T6 — closeout**: `dart format` on touched files, `dart analyze`, full
  suite re-run on the final revision, `outputs/gh-2892/response.md` (+ root
  `outputs/response.md` mirror), plan snapshot removed from the branch.

## Decisions

- **Default ratio `0.20`, not the Architecture-prose `0.25`**: AC2, the
  capability table, UT-2 and Open-Questions pin `0.20`; AC2's 160k/700k
  (22.8%) must RUN the pass — impossible at 0.25. Binding criteria win.
- **`--continue` does not exist in this CLI**: the repo's session-reuse
  flags are `--session <name>` and `--resume/--r`; `explicitSessionTarget =
  config.sessionName != null || config.resume`. The skip reason keeps the
  ticket-pinned string `'ephemeral print run (no --session/--continue)'`.
- **"Explicitly forced to 'always'"** = `--compact-on-exit` flag or truthy
  `FA_COMPACT_ON_EXIT` (CLI/env surface only). The YAML bool stays a plain
  kill-switch/enable with `named-only` semantics — a config file merely
  carrying the default `true` must not defeat the ephemeral gate.
- **Timeout mechanism**: reuse the gh-740 M1 per-attempt budget +
  child-token cancellation (`attemptBudget` on the compactor) rather than a
  second timer — the exit pass passes
  `min(compactionJudgeBudgetSeconds, compactOnExitTimeoutSeconds)`; mid-run
  callers pass nothing and keep 300s.
- **Ephemeral gate order**: after the kill switch, before engine-enabled /
  abort / floor checks (matches the ticket's decision flow).

## Open questions

- None blocking (ticket says so). The 0.25-vs-0.20 prose conflict is resolved
  above and documented in rca.md; not worth a needs-input round.
