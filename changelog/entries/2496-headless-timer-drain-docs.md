---
type: fix
scope: cli
issue: 2496
---

- fix(tools): document the headless timer/job asymmetry of `schedule_message`
  (gh-2496) — armed timers never held a headless run (the gh-1459 drain
  counts only subagents and live shell jobs; the process exits and the
  record delivers on the NEXT run start), but the tool text said only
  "it survives restarts", so agents armed timers as in-run waits and the
  probe run 46196474435 silently lost its PONG. The tool description now
  states the semantics (headless may exit before the timer fires;
  delivery on next start; use a background shell job for in-run waits;
  never poll with timers in factory runs), `docs/agents/cli.md` gained a
  headless-exit bullet naming the asymmetry and the `--wait-for-jobs`
  opt-in, and the sdk-subsystems drain paragraph records that timers are
  outside the drain condition by design (a far-future timer would pin a
  factory runner for the whole `headless.shellJobDrainMs` ceiling — that
  is why Option B was rejected). New suite
  `test/cli/agent_cli_headless_timer_drain_test.dart` pins the probe
  end-to-end: prompt exit inside a 20s timer, the "1 timer armed" detach
  summary on stderr, no in-run delivery, and the tool-text contract.
