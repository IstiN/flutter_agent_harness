# gh-2869 plan — headless drain honors the wall-clock ceiling

## Tasks

- [x] **T1 — RED reproducer (IT-1)**: `test/cli/agent_cli_headless_shell_job_liveness_test.dart` — `_livenessShape` with a jittering fake `waitingSleep` (advances `max(0, d − 3ms)`), a 16-minute job at 5m quiet: expect exactly 3 notices (5m/10m/15m), no `detached` in output, settle turn delivered, exit 0.
  - verify: `dart test test/cli/agent_cli_headless_shell_job_liveness_test.dart --plain-names "jitter"` — RED exactly as the RCA prediction (detaches `round cap (10 rounds)` at 5m with 0 notices).
- [x] **T2 — pure helpers + UT-1/UT-2**: `lib/src/cli/headless_config.dart`: `headlessDrainEarlyWakeToleranceMs`, `headlessDrainReactionCap = 64`, `headlessDrainSleepBoundary(...)`, `headlessDrainBoundaryReached(...)`, `headlessDrainDetachCause(drainMs, reactionCapEnded)` → `reaction cap (64 reactions)` clause; UT-1 (early wakes −5ms/−1ms/exact/≤0 with steerDue false|true, no zero-duration unconsumed spin state) and UT-2 (ceiling `now == deadline`, `now > deadline`, `shellDrainDisabled` shell vs subagent) in `test/cli/headless_config_test.dart`.
  - verify: `dart test test/cli/headless_config_test.dart` — UT-1 RED first (missing symbols), then GREEN after T2 lands.
- [x] **T3 — GREEN lifecycle rewrite**: `lib/src/cli/agent_cli_lifecycle.dart`: `awaitHeadlessBackgroundJobs` → wall-clock-authoritative `while` loop counting only reaction runs (isBusy rounds) against `headlessDrainReactionCap`; `_headlessDrainRound` → returns whether a reaction ran, sleeps via a monotonic forward sleep-to-boundary leg (tolerance arrival / re-sleep remainder / no-progress guard); drop the stale "or its round cap" clause from `headlessDrainActiveNoticeText`.
  - verify: T1 green; `dart test test/cli/agent_cli_headless_shell_job_liveness_test.dart test/cli/agent_cli_headless_shell_job_drain_test.dart test/cli/agent_cli_headless_drain_notice_test.dart test/cli/agent_cli_headless_seal_test.dart` green.
- [x] **T4 — update old-cap-pinned tests**: `test/cli/agent_cli_headless_shell_job_drain_test.dart` chained test → never-settling job at 1s quiet under a fake instant clock detaches naming `reaction cap (64 reactions)` (not the ceiling) only after 64 real reaction turns; `test/cli/headless_config_test.dart` detach-cause group wording.
  - verify: `dart test test/cli/agent_cli_headless_shell_job_drain_test.dart test/cli/headless_config_test.dart` green.
- [x] **T5 — new IT-2/IT-3/IT-4/E2E-1**: IT-2 high-crossing (30m/1m, job settles 22m, 2 helper jobs → 0 detached); IT-3 15 probe-suppressed crossings (zero detach, settle runs); IT-4 never-settling job under jitter reaches `drain ceiling` (never hangs, never `reaction cap` early); E2E-1 new `test/cli/agent_cli_headless_real_timer_drain_test.dart` — real `Future.delayed` timers, 2500ms ceiling/150ms quiet, ~900ms job: drains to completion, settle turn runs, zero `detached` lines.
  - verify: `dart test test/cli/agent_cli_headless_shell_job_liveness_test.dart test/cli/agent_cli_headless_real_timer_drain_test.dart`.
- [ ] **T6 — full suite + outputs**: configured unit-test command on the final revision; `outputs/response.md`; changelog entry.
  - verify: `dart test --exclude-tags integration` (or repo-configured gate) green; outputs written.

## Decisions

- Loop shape: `while (true)` guarded by `_headlessDrainAction` (exit/detach/drain) + `reactions >= headlessDrainReactionCap` break; the cap counts only rounds where `isBusy` was true after the wake (settle or steered-liveness reaction run) — timer wakes and probe-skipped crossings cost zero (I3, AC3).
- Boundary arrival: early wakes within `headlessDrainEarlyWakeToleranceMs = 25` count as reached (real OS timer slack + NTP slew is 1–20 ms per the pinned platform facts; AC1 covers 1..25 ms); larger undershoots re-sleep `boundary − now` without consuming budget (I2); zero-clock-progress wakes are bounded by a 200-spin guard raising `StateError` (E5).
- `headlessDrainRoundSleep` keeps its current zero-spin clamp semantics (run 38120494810) unchanged; the new pure helpers compose with it.
- Detach attribution: `reactionCapEnded` names `reaction cap (64 reactions)`; the ceiling path stays `drain ceiling (<drainMs> ms)` (AC4).
- The 64-reaction cap covers `ceil(30m/1m)=29` crossings + helper settles + settle (AC2/IT-2 ≈ 24–32) with headroom, satisfying "≥ ceil(drainMs/quietMs) + maxJobs or ≥ 64".

## Open questions

None — the ticket pins invariants, tolerances and the test matrix.
