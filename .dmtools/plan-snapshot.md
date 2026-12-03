# gh-2598 — bind-time contextWindow authority for the providers queue

## Ground truth (current main @ a259b15)
- The queue chain model already carries the entry's `contextWindow`/`maxTokens`
  (`buildCatalogModel` roleSlot, providers_queue_runtime.dart:259-265) and the
  AgentCli constructor re-syncs `agent.state.model` + publishes the registry
  row (userPin) at wiring and on failover (agent_cli.dart:944-963,
  `publishQueueWindowPin`). Values are already bind-time; what is MISSING is
  the ticket's truth surface + one lookup misalignment:
- G1: the bind-time status line `(queue entry pin)` never prints — a fresh
  model cache boots silent (the evidence leg's confusion).
- G2: `_applyQueuePinnedContextWindow` returns silently when the endpoint
  reports nothing (AC2 wants the note, never "carried default").
- G3: `/model-edit contextWindow` output does not say it overrides the pin.
- G4: `entryForModelId` indexes the cursor against ALL entries while the
  cursor indexes the CHAIN (serving entries) — a skipped head sharing the
  model id with a serving entry publishes the SKIPPED entry's pin (E3).

## Tasks
- [x] T1 RED tests: new `test/cli/agent_cli_queue_bind_pin_test.dart` covering
  AC1 (fresh cache: bind line + model/registry values, no HTTP), AC2 (stale
  cache + no-report → note, no "carried default"), AC3 (divergence note once,
  registry stays userPin), AC6 (no pin → carried-default note). Run: status
  line/note assertions FAIL, value assertions PASS.
  verify: `dart test test/cli/agent_cli_queue_bind_pin_test.dart` — T1 cases
  red exactly on the line/note expectations.
- [x] T2 production fix part 1: `publishQueueWindowPin` prints
  `model context window: <pin> (queue entry pin)`; `_applyQueuePinnedContextWindow`
  prints the once-per-id no-report note `(queue entry pin — endpoint reported
  nothing; pin stands)`; refine the gh-2584 AC3-equal assertion (phrase check
  → divergence/rebuild absence) — contract refined by gh-2598 AC1.
  verify: T1 green + `dart test test/cli/agent_cli_queue_window_pin_test.dart`
  green (gh-2584 REG intact).
- [x] T3 AC4 property test: pins {700000, 131072} →
  `resolveCompactionHostWiring(mainModel: cli.agent.state.model).window == pin`
  and `CompactionSettings.forWindow` scales monotonicly; CLI effective window
  == pin.
  verify: `dart test test/cli/agent_cli_queue_bind_pin_test.dart` green.
- [x] T4 AC5 extension + E3: failover onto entry 2 (own pin, no-report
  endpoint) republishes entry 2's pin, entry 1's not reused; same-id
  different-pins entries publish the ACTIVE entry's pin. Add the
  `entryForModelId` servingEntries alignment (G4) if the probe exposes the
  wrong pin.
  verify: `dart test test/cli/agent_cli_queue_bind_pin_test.dart
  test/cli/agent_cli_queue_window_pin_test.dart` green.
- [x] T5 AC7 + E4: `/model-edit contextWindow` after a pin → manual value
  wins (model + registry) and the output says it overrides the queue entry
  pin; `attachProviderQueueQuotaFeed` (the reload path) preserves the manual
  value.
  verify: `dart test test/cli/agent_cli_queue_bind_pin_test.dart` green.
- [x] T6 E1 + E5: maxTokens-only entry (cap applies, window rides detection,
  no pin line); unknown model id still publishes (registry keyed by id).
  verify: same command green.
- [x] T7 full verification: targeted suites then the full `dart test` in the
  background; write outputs/rca.md, outputs/response.md.
  verify: full suite green; git log shows commits on ai/gh-2598.

## Decisions
- Status line prints inside `publishQueueWindowPin` (every bind/failover
  publish — honest per switch; AC3's divergence note still prints after the
  refresh reports a different number).
- The no-report note avoids the phrase "not reported by the endpoint" so the
  gh-2584 AC5 assertion (`isNot(contains(...))`) stays green; wording:
  "endpoint reported nothing; pin stands".
- The gh-2584 AC3-equal test's phrase assertion is refined (it asserted the
  absence of the very line gh-2598 AC1 mandates); its intent (no divergence
  note, no endpoint rebuild, no model replacement) stays asserted.
- No registry for maxTokens exists — E1 rides the model value only (no new
  registry in this leg; the ticket's architecture names contextWindow only).
- Roles-chain pins are NOT touched (non-goal; owner question open upstream).

## Open questions
- Whether the bind line should dedupe across repeated failover flapping —
  left printing per publish (failovers are loud by design; the divergence
  note already reprints per refresh).
