---
type: feat
scope: compaction
---

- feat(compaction,cli): the model-adjacent tuning moves through env config — per-entry
  `compaction` block in the provider queue + `FA_COMPACTION__*` env overrides, one
  documented precedence (gh-2582; docs/compaction.md §"The env + queue channels"). A
  factory experiment (700k window + softRatio) is a variable edit, never a PR:
  queue entries carry `provider_config.compaction` (strict parse through the shared
  `CompactionTuning.fromSection` — a bad value is a boot `ConfigException`, an unknown
  block key warns) and the ACTIVE entry's block wins the session wholesale, so a
  fallback switches the tuning with the model; hosts without a queue set the knobs via
  `FA_COMPACTION__{SOFT_RATIO,TRIGGER_RATIO,RESERVE_TOKENS,KEEP_RECENT_TOKENS,
  HANDOVER__MAX_TOKENS,HANDOVER__HYSTERESIS_TURNS}` — strict values, the boot fails
  naming the variable and the accepted range, every set variable is named in the boot
  diagnostics. Precedence: queue entry block > env > project file > global file >
  `forWindow` curve (`models.overrides` unchanged). Provenance: `/compaction` prints
  the effective knobs + winning layer, `fa config get compaction.<knob>` prints the
  bare value on stdout and names its source on stderr
  (`queue`/`env`/`project`/`global`/`default`), `fa config check` lists the
  env-sourced keys (a bad value is a check error). Both channels are CLI/host-only:
  the env channel is declared `cliOnlySettings` — apps have no process env and no
  queue-driven serving path, so they honor the `compaction:` yaml section (the same
  knobs) only.
