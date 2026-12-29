# gh-2495 — anti-poll guard (plan)

Detect sleep+status polling cycles with no state change (the gh-2461
identical-call guard cannot: job ids vary) and steer to the headless drain.

## Tasks

- [x] T1: RED — unit tests `test/agent/poll_guard_test.dart`: poll-shape
      classifier (`bash` no-op tick segments: sleep/echo/printf/true/:;
      `bash_job` action status/output), cycle shape key (id-agnostic),
      state signature (job-id-normalized result text), streak machine
      (notice at 3 unchanged cycles, abort at 6, reset on changed
      output/shape/steering, error-only results transparent, multi-call
      cycles 2+ jobs).
      verify: `dart test test/agent/poll_guard_test.dart` fails —
      `poll_guard.dart` / its symbols do not exist yet (predicted:
      compile errors naming the missing production symbols).
- [x] T2: GREEN — implement `lib/src/agent/poll_guard.dart`
      (`AntiPollLoopGuard`, thresholds 3/6, `classifyPollToolCall`,
      `pollTurnShape`, `pollCycleSignature`) + barrel export.
      verify: T1 command green.
- [x] T3: RED — loop test `test/agent/gh2495_poll_guard_loop_test.dart`
      with a scripted provider: (a) poll pattern with VARYING job ids
      (bash tick + bash_job output) → notice rides request 4, abort at
      cycle 6; (b) legitimate watch loop with CHANGING log tails → no
      notice/abort, run continues; (c) composition: byte-identical
      poll-shaped calls with equal thresholds → exactly ONE notice on the
      double-armed turn (gh-2461 wins, no double-fire);
      (d) steering arrival resets the poll streak.
      verify: command fails — config fields/guard wiring missing
      (predicted: compile error on the new `AgentLoopConfig` fields).
- [x] T4: GREEN — wire `AgentLoopConfig.antiPollNoticeThreshold`
      (default 3) + `antiPollAbortThreshold` (default 6), construct
      `AntiPollLoopGuard` in `_runAgentLoop` (null when disabled), feed
      every turn, generalize `_applyIdenticalCallVerdict` into one
      verdict applier (identical non-none wins; poll applies only when
      identical is none), steering reset in `_injectTurnBoundaryMessages`,
      copyWith fields.
      verify: T3 command green.
- [ ] T5: full gate on final revision.
      verify: `dart format` on touched files (no diff), `dart analyze`
      clean, full `dart test` green.

## Decisions

- Escalation = gh-2461-style notice-then-honest-abort (NOT force-yield):
  consistent sibling behavior, works in every host.
- No new yaml/CLI knobs — gh-2461 shipped thresholds as loop defaults
  without yaml plumbing; `≤ 0` disables, same doctrine.
- Poll turn = EVERY call poll-shaped (bash no-op tick or bash_job
  status/output); any substantive call in the turn resets. Shape key is
  id-agnostic (sorted tool+action labels); state signature = job-id-
  normalized result text (ids vary across cycles by design).
- Interactive REPL needs no special case: steering resets the streak
  (same doctrine as gh-2461), notice-only first anyway.

## Open questions

- None blocking; the "force-yield when background jobs are the only
  pending work" escalation variant is consciously not taken (Decisions).
