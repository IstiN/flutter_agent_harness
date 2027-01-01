---
type: fix
scope: env
issue: 2891
---

- fix(env): gh-2891 bash-tool child shells no longer inherit `fa`'s per-process boot env —
  `FA_LOG_FILE` is scrubbed from every `IoExecutionEnv` spawn (foreground `exec` AND
  background `startShellJob`, sandbox included) with `includeParentEnvironment: false`, so a
  nested `fa` inside a `bash` tool call can no longer open the parent's live trace with
  `O_TRUNC` and NUL-hole it (runs 52811971845 / 52910922143 / 52911279893). Caller-supplied
  `ShellExecOptions.env` overrides and inline `FA_LOG_FILE=/tmp/child.log fa …` assignments
  still win; session correlation (`FAH_SESSION_*`) and secrets are untouched. New pure policy
  lib `FaBootEnvScrubber` + `faPerProcessBootEnvVars` (v1 core = `FA_LOG_FILE`; the
  `FA_PROVIDER_*` tier stays an opt-in follow-up) and the `BootEnvScrubExecutionEnv` decorator
  wired at CLI boot below `SessionVarsExecutionEnv`/`SecretsExecutionEnv`.
- ci: the gradle classpath prewarm rides out longer Maven Central 429 windows — 6 attempts
  (30/60/120/240/480s ≈ 15.5 min, run 53074328222) and the `build-android` CI ceiling grew
  20→40 min to carry ladder + build; guarded by static tests (gh-2905 rework).
