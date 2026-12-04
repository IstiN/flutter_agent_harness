# gh-2623 plan — provider-phase steering interrupt vs maxSteeringTurns cap

## Tasks

- [x] T1 — RCA (`outputs/rca.md`) + RED reproduction tests in
  `test/agent/agent_loop_steering_yield_test.dart`: rewrite the retracted
  `#1923` cap test to the fixed contract (UT-STEER-CAP-1), add
  UT-STEER-CAP-2 (mid-stream stall at cap), UT-STEER-RACE-1 (empty drain
  after fire), UT-TOOL-YIELD-CAP-1 (tool-phase yield respects cap).
  verify: `dart test test/agent/agent_loop_steering_yield_test.dart` — new
  tests FAIL on current code, existing REG tests still pass.
- [x] T2 — Gate 1: cap-aware pre-fire guard. `streamAssistantResponse` /
  `retryEmptyCompletion` gain `bool Function()? canInterruptForSteering`;
  `_SteeringYieldWatch` checks it before every fire (and before arming
  stall watches); `_runAgentLoop` supplies the cap closure.
  verify: UT-STEER-CAP-1/2 green; REG suite green.
- [x] T3 — Gate 2: `_resolveAttemptOutcome` empty-drain safety net — when
  `firedForSteering` and `drainSteering()` returns `[]`, reset the token
  and resubmit with steering interrupts disarmed (`AttemptOutcome`
  carries `steeringInterruptDisarmed`); no AC4 notices, no retry budget.
  verify: UT-STEER-RACE-1 green (reset, no notices, resubmit once, stop).
- [x] T4 — AC3: `_runToolCallPhase` gates `yieldSource.cancel` on the
  same cap guard (user steering at cap never backgrounds a foreground
  tool; cap-exempt notices still yield).
  verify: UT-TOOL-YIELD-CAP-1 green.
- [x] T5 — Cap-exempt system-notice lane: `Agent` notice queue
  (`steerNotice` / `hasPendingNotices`), `AgentLoopConfig`
  `getPendingSystemNotices` + `hasPendingSystemNotices`, `pollSteering`
  drains notices before/outside the cap without counting extensions;
  CLI `_deliverJobNotice` + `_steerAdoptedLiveness` route to the lane.
  verify: new IT-SHELL-STEER-style test green; analysis clean.
- [x] T6 — IT-SHELL-STEER-25: >20 shell job notices across one run, all
  delivered, no abort, run settles stop.
  verify: dedicated test green.
 - [x] T7 — Full suite + gates: `dart analyze`, `dart format`,
  `dart test test/agent/ test/cli/` then full `dart test`.
  verify: all green, no regressions.
- [ ] T8 — Outputs: response.md, completion post-check, ledger.

## Decisions

- D1: Gate 1 guard is a loop-owned closure
  `steeringExtensions < maxSteeringTurns || hasPendingSystemNotices()` —
  evaluated lazily at fire time (cap cannot change mid-attempt; notices
  can arrive mid-attempt and are deliverable by interrupt).
- D2: Gate 2 disarms steering interrupts for the REST of the current
  `streamAssistantResponse` call (loop-free by construction); queued
  steering still delivers at turn boundaries; the next streamed response
  gets fresh watches.
- D3: Notice lane = dedicated queue on `Agent` drained with
  `QueueMode.all` (batch), fired through the same `steeringArrived`
  stream so unproductive waits wake; bypasses `userMessageGuard`
  (machine-generated records, same seat as `queueContextNotice`).
- D4: `pollSteering` appends notices AFTER budget steering; extensions
  count only budget steering.
- D5: CLI shell-job notices (`_deliverJobNotice`, `_steerAdoptedLiveness`)
  call `steerNotice` when busy; the idle `startRun` path is untouched.

## Open questions

- Q: should the notice lane count into `pendingSteeringCount` (budget
  ladder rung-1 gate)? A: no — notices are exempt from the chatter
  budget; the gate reads the steering queue only.
