---
type: fix
scope: agent
issue: 2623
---

- fix(agent): the provider-phase steering interrupt (`_SteeringYieldWatch`)
  no longer kills an in-flight provider request into a fatal
  `StopReason.aborted` (`✗ agent aborted: Request was aborted`, exit 1)
  when the run's `maxSteeringTurns` budget is exhausted or a drain race
  comes back empty (gh-2623). Two gates: Gate 1 — the watch evaluates a
  loop-supplied `canInterruptForSteering` guard
  (`steeringExtensions < maxSteeringTurns || a cap-exempt notice is
  pending`) before every fire and stall arm, so at-cap steering never
  cancels the live request: the attempt finishes and the run settles at
  the boundary with the undelivered steering queued for the next run.
  Gate 2 — when the interrupt DID fire and `drainSteering()` returns
  empty (lost race, guard filter, cap reached in the gap),
  `_resolveAttemptOutcome` resets the cancel token and resubmits the same
  context with steering interrupts disarmed for the rest of the streamed
  response (zero `StopReason.aborted` leakage, zero AC4 notices, zero
  retry budget, no cancel/resubmit spin). The tool-phase soft-yield
  (`_runToolCallPhase`) respects the same guard — capped steering no
  longer backgrounds a foreground tool for a steer that cannot be
  delivered this run. Local background shell-job lifecycle notices
  (`agent_cli_waiting.dart` `onShellJobSettled` / `onSurvivorsAdopted` /
  `onAdoptedLiveness`) move from `agent.steer` to the new cap-exempt
  system-notice lane (`Agent.steerNotice`, `AgentLoopConfig`
  `getPendingSystemNotices` + `hasPendingSystemNotices`): drained as one
  batch at every poll outside the 20-turn anti-chatter budget, so 20+
  background bash jobs in one dev leg (the gh-2620 run
  47385128157 failure: 22 notices aborted the 174th request) deliver
  every completion notice without starving or aborting the run. Genuine
  user esc / SIGINT / `agent.abort()` and run-idle watchdog aborts are
  untouched. Pinned by `UT-STEER-CAP-1/2`, `UT-STEER-RACE-1`,
  `UT-TOOL-YIELD-CAP-1` in `test/agent/agent_loop_steering_yield_test.dart`
  (the #1923 cap contract test rewritten to the fixed semantics) and
  `IT-SHELL-STEER-25` in `test/cli/agent_cli_waiting_integration_test.dart`.
