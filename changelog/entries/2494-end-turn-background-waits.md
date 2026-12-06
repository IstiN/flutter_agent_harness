---
type: fix
scope: agent
issue: 2494
---

- fix(agent): teach end-turn waiting for background shell jobs (gh-2494).
  The headless drain already held runs alive and woke them on settle
  (`headless.shellJobDrainMs` + `onShellJobSettled`), but every
  model-facing guidance surface taught polling instead: the bash
  description said "check progress with bash_job", the
  `background: true` result repeated it, `autoBackgroundHandbackText`
  said "or poll progress with bash_job", and the drain's start line went
  only to the host. Factory run 46186528757 (gh-2479) spent 81 minutes
  in 201 `sleep 55; echo tick` cycles plus 214 `bash_job output/status`
  calls and died unfinished; the gh-2554 recurrence made 499 model
  requests / 472 shell calls. Three surfaces:
  (1) guidance — bash description (token-budget-neutral, ~13-token
  headroom kept), background start result, bare-sleep denial,
  auto-background + soft-yield handbacks, and the `bash_job` description
  now teach "when only the job remains, do other work or end your turn —
  the settle notice wakes you; bash_job status/output stays for a
  purposeful inspection, stop unchanged";
  (2) runtime channel — the first headless drain round with live,
  notification-eligible shell jobs emits exactly ONE bounded
  model-visible `<system-notice>` (`headlessDrainActiveNoticeText`:
  ids/counts/quiet-drain config facts, honest ceiling/detach fallback,
  never a command body or log content) through the cap-exempt notice
  lane (`Agent.steerNotice`), so it is delivered at the settle reaction
  run's start poll — zero extra model turns; no-job and
  `shellJobDrainMs: 0` paths emit no promise;
  (3) docs — `docs/bench.md` (new § Background-job waits: good/bad
  patterns, both evidence sets, one shell-side watcher with a break
  condition), `docs/agents/cli.md`, and `docs/agents/sdk-subsystems.md`.
  Scheduling, settle/quiet cadence, probe suppression, ceiling/round
  detach, auto-background and adoption behavior are unchanged.
  Tests: `test/tools/bash_end_turn_guidance_test.dart` (UT-1 + REG-1
  guard), `test/cli/agent_cli_headless_drain_notice_test.dart` (IT-1
  once/silence/kill-switch + IT-3 canary privacy), updated pins in
  `shell_jobs_test.dart` (sleep-denial advice) and the liveness harness
  (notice-run classification reads whole call-time snapshots).
