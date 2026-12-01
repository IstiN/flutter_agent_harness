# Card W2-1 — agent_loop.dart partless

Wave 2 · medium · 11 files · after W0-2 · parallel with W1/W2-2 (disjoint)
Family: `lib/src/agent/agent_loop.dart` (aggregate 5892, 10 parts, 73 cross refs)
Recipe: [README §Why this is mechanical](../README.md) — read it first.

CORE-RISK family: the agent loop is the heart of the SDK and its tests are
the widest. Moves/renames only — any behavioral temptation is out of scope.

## Scope (exact files)

Parent `lib/src/agent/agent_loop.dart` (1935) + parts (in `lib/src/agent/`):

| part | lines | top-level |
|---|---:|---|
| agent_loop_stuck_supervision.dart | 873 | `_SupervisedRun`, `_escalateStuckCall` |
| agent_loop_tool_calls.dart | 726 | `_executeToolCalls`, `_failToolCallsFromTruncatedMessage` |
| agent_loop_message_cap.dart | 721 | `MessageCapRelief` (PUBLIC typedef), `_MessageCapHealStep` |
| agent_loop_steering_yield.dart | 460 | `_steeringInterruptResubmit`, `_resolveAttemptOutcome` |
| agent_loop_foreground_budget.dart | 338 | `_finalizeBudgetEscalation` |
| agent_loop_events.dart | 310 | `StuckFollowUpAction` (PUBLIC enum) |
| agent_loop_image_recovery.dart | 168 | |
| agent_loop_empty_completion.dart | 146 | `retryEmptyCompletion` (PUBLIC fn) |
| agent_loop_finalize_gate.dart | 123 | `_emitFinalizeGateFold` |
| agent_loop_entry.dart | 92 | `AgentEventStream` (PUBLIC class) |

PUBLIC names above MUST remain exported by the parent (`export` lines) —
the barrel exports `agent_loop.dart` and downstream code uses these.

## Steps

1. One part at a time, analyzer-driven (README recipe). Promote cross-boundary
   privates with `@internal`.
2. Parent last: drop `part`s, import the 10 libraries, `export` the 4
   public names (`AgentEventStream`, `StuckFollowUpAction`,
   `MessageCapRelief`, `retryEmptyCompletion`) — same names, same types.
3. `dart analyze` → fix → repeat.
4. Regenerate baseline: `agent_loop` family entry GONE.

## Split trigger

If the promoted-symbol surface exceeds ~2.5k diff lines, split into 2 PRs:
(a) tool_calls + message_cap + stuck_supervision, (b) the rest — same
recipe, sequential PRs.

## Acceptance

- [ ] No `part`/`part of` in the family; parent exports the 4 public names.
- [ ] Baseline: agent_loop entry GONE.
- [ ] `dart analyze` clean; `dart test test/agent` green (widest loop
      coverage lives there; include
      `test/agent/agent_loop_*` and steering/stuck-supervision suites).
- [ ] Moves/renames only.

## Verification commands

```bash
dart pub get && dart pub get --directory=office_addin/dart && dart analyze
dart test test/agent --concurrency=8
dart pub global run crap4dart check --baseline
grep -rn "^part\|^part of" lib/src/agent/agent_loop*.dart || echo OK
```
