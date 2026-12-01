# Partless transition — crap4dart 0.15 → 0.32 (issue #2546)

Master plan for eliminating hand-written `part` groups so the aggregate loc
lens (`is_aggregate_parts`, crap4dart 0.32.0) passes without a permanent
baseline. Every card is behavior-preserving: code is MOVED and RENAMED, never
redesigned. Specs under `cards/` are issue-ready (1:1 paste into gh issues).

## Owner decisions (2026-12-01, binding)

1. **Aggregate lens everywhere**: core `crap4dart.yaml`, `crap4dart.loc-scope.yaml`,
   and `flutter_app/crap4dart.yaml`.
2. **No flutter_app baseline** (none exists today). The app config therefore
   flips `is_aggregate_parts: true` only in the FINAL app card (W5-7), after
   all 6 app families are partless — CI stays green without a baseline.
3. **Promoted privates**: `@internal` (package:meta) first; public with a
   doc comment only where `@internal` is impossible. Prefer promotion over
   redesign; extract a class only when promotion would expose a tangled
   state ball.
4. **PR flow**: one card = one small PR (factory dev legs). Cards within one
   family run SEQUENTIALLY (shared files + baseline); different families run
   in PARALLEL (disjoint file sets). Never push to main directly.

## Why this is mechanical

All files inside every bypass family are already ≤ 2800 lines (that is what
"bypass" means: every file green, aggregate over). Dart libraries are
single-file; killing a `part` directive therefore needs NO shrinking:

1. Drop `part 'x.dart';` from the parent, drop `part of` from `x.dart`,
   give `x.dart` its own import block.
2. Promote every private symbol that crosses the new file boundary
   (analyzer lists each one: `undefined name '_foo'`). Distinct files may
   both expose same-named symbols — Dart resolves local-vs-imported; fix
   only what the analyzer flags.
3. Re-export from the parent whatever the old library exposed publicly:
   append `export 'x.dart';` (export never leaks privates). Resolve export
   collisions with `show`/`hide`.
4. Every promoted symbol (private → public) gets a ONE-LINE `///` doc
   comment — the `public_docs` gate (error severity) requires dartdoc on
   every public declaration, and this transition must not turn a
   part-elimination into a docs project. Template:
   `/// Internal: shared across the <family> facade files.`
5. `dart analyze` → fix → repeat. Targeted tests → full gate at wave
   milestones only.

The parent file stays the facade: same public API, barrel
(`lib/flutter_agent_harness.dart`) and tests keep importing the parent.

**Anti-goal (hard rule in every card):** no logic changes, no "while I'm
here" cleanup, no reformatting, no layering enforcement. Dart allows
cyclic imports; acyclicity is a later concern, not this transition's.

## Current state (measured 2026-12-01, `part_survey.dart`)

Core config (`sources: [lib, bin]`, loc 2800, baseline `.crap-baseline.json`):

| family | aggregate | part files | max file | cross-file private refs |
|---|---:|---:|---:|---:|
| `lib/src/cli/agent_cli.dart` | 37 025 | 81 | 2 212 | 3 807 (1 481 decls) |
| `lib/src/cli/fa_tui.dart` | 6 148 | 23 | 1 696 | 255 |
| `lib/src/agent/agent_loop.dart` | 5 892 | 11 | 1 935 | 73 |
| `bin/fah.dart` | 4 482 | 11 | 2 363 | 94 |
| `lib/src/tools/builtin_tools.dart` | 4 239 | 9 | 1 605 | 29 |
| `lib/src/cli/cli_config.dart` | 2 880 | 2 | 2 567 | 11 |

App config (`flutter_app/crap4dart.yaml`, loc 2800, NO baseline):

| family | aggregate | part files | max file |
|---|---:|---:|---:|
| `flutter_app/lib/services/agent_service.dart` | 7 356 | 20 | 2 678 |
| `flutter_app/lib/ui/widgets/wide_layout_shell.dart` | 4 594 | 13 | 1 775 |
| `flutter_app/lib/ui/screens/settings.dart` | 4 469 | 6 | 1 857 |
| `flutter_app/lib/ui/screens/onboarding_screen.dart` | 4 378 | 2 | 2 597 |
| `flutter_app/lib/sandbox/sandbox_builtins.dart` | 3 950 | 4 | 2 676 |
| `flutter_app/lib/sandbox/wasm_shell.dart` | 3 565 | 8 | 1 245 |

`test/` + `example/` have ZERO part groups (loc-scope config unaffected).
Audit source: `~/Documents/IstiN/audit/part-loc-research-2026-11-30/`.

## Waves and cards

| card | spec | scope | size | parallel? |
|---|---|---|---|---|
| W0-1 | [cards/wave0-1-pin-0-32.md](cards/wave0-1-pin-0-32.md) | ci.yml pin 0.15→0.32 + new-gate triage | tiny | first |
| W0-2 | [cards/wave0-2-aggregate-lens.md](cards/wave0-2-aggregate-lens.md) | `is_aggregate_parts` core + loc-scope + baseline | tiny | after W0-1 |
| W1-1 | [cards/wave1-cli-config.md](cards/wave1-cli-config.md) | cli_config partless (1 part) | tiny | after W0-2 |
| W1-2 | [cards/wave1-builtin-tools.md](cards/wave1-builtin-tools.md) | builtin_tools partless (8 parts) | small | after W0-2 |
| W2-1 | [cards/wave2-agent-loop.md](cards/wave2-agent-loop.md) | agent_loop partless (10 parts) | medium | after W0-2 |
| W2-2 | [cards/wave2-fah-entry.md](cards/wave2-fah-entry.md) | bin/fah.dart partless (10 parts) | medium | after W0-2 |
| W3-1 | [cards/wave3-fa-tui-1.md](cards/wave3-fa-tui-1.md) | fa_tui view cluster partless (10 parts) | medium | after W0-2 |
| W3-2 | [cards/wave3-fa-tui-2.md](cards/wave3-fa-tui-2.md) | fa_tui state cluster partless (12 parts) | medium | after W3-1 |
| W4-0 | [cards/wave4-0-agent-cli-coupling-map.md](cards/wave4-0-agent-cli-coupling-map.md) | coupling artifact for agent_cli clusters | doc-only | after W0-2 |
| W4-1..N | draft index below | agent_cli clusters (81 parts, 37k) | ~12-14 cards | after W4-0 |
| W5-1..7 | draft index below | app families (53 parts, 27k) | ~10 cards | parallel track, after W0-2 |

### W4 draft cluster index (final file lists pinned by W4-0's artifact)

- **W4-1 shared kernel**: accessors, io, ext, test_seams, persist, diag_log,
  logging, usage_ledger, banner, theme (~2.5k) — goes FIRST so later
  clusters promote less.
- **W4-2 repl core a**: run, run_orchestration, repl_boot, lifecycle (~2.7k).
- **W4-3 repl core b**: input, steering, waiting, composer, chain_gate,
  budget, context_notices, spill, prompt (~3.5k).
- **W4-4 slash commands**: agent_cli_commands, agent_commands,
  approval_commands, skill_commands (~3.3k).
- **W4-5 session/trajectory**: session_commands, trajectory_commands,
  agent_cli_session, agent_cli_viewer, agent_cli_handoff (~4.5k).
- **W4-6 providers a**: provider_commands, provider_commands_chatgpt,
  provider_commands_copilot, provider_commands_openrouter,
  provider_flow_helpers, provider_models, provider_model_coherence (~5.5k).
- **W4-7 providers b**: provider_keys, provider_key_persist,
  provider_export_command, provider_proxy_gate, provider_codemie_sso,
  codemie_provider_commands, aiin_provider_commands,
  chatgpt_import_command, agent_cli_provider_presets (~4.8k).
- **W4-8 settings a**: settings_flow + consts + auto_update + power +
  context_cap + model_caps (~2.6k).
- **W4-9 settings b**: settings_flow media_slots + images + mcp_servers +
  config_sync + redaction + harness_mode (~2.0k).
- **W4-10 compaction/exit**: agent_cli_compaction, exit_compaction,
  headless_exit, model_caps, agent_cli_config (~3.2k).
- **W4-11 hub/subagents**: agent_hub_cli, inbox, subagent_board, herdr,
  network, working_set, handoff (~3.5k).
- **W4-12 tools/integrations**: tools, mcp, mcp_print, cube, jsr,
  plugin_records, hep_io, wire_serve, pickers, ext (~4.0k).
  (Cluster membership is a draft; W4-0's coupling artifact decides final
  file lists — a part goes where its strongest coupling is.)

### W5 draft card index (app track)

- **W5-1..3 agent_service** (20 parts → 3 cards, biggest first).
- **W5-4 wide_layout_shell** (13 parts → 2 cards) — UI, goldens mandatory.
- **W5-5 settings screen** (6 parts) — UI, goldens mandatory.
- **W5-6 onboarding_screen** (2 parts) — UI, goldens mandatory.
- **W5-7 sandbox_builtins + wasm_shell** (12 parts, low coupling) → 2 cards.
- **W5-8 final**: flip `is_aggregate_parts: true` in
  `flutter_app/crap4dart.yaml` (owner: no baseline file). LAST app card.

## Baseline policy (core only)

`.crap-baseline.json` records the 6 families from W0-2 onward. The file
carries ERROR-severity gates only (duplication + similarity + the 6
aggregate loc entries, ~270 lines of JSON); warning findings stay live
signals and are NOT baselined.

**Execution note (local run, binding for all children):** children never
touch `.crap-baseline.json`, `crap4dart.yaml`, `crap4dart.loc-scope.yaml`,
or `ci.yml`, and never commit. Each card's "regenerate baseline" step is
ORCHESTRATOR-side: after a card lands, the orchestrator surgically edits
the family's loc entry (number update for a partial family like fa_tui
W3-1, entry removal when the family completes) and commits the card.
Rationale: a wholesale `--save-baseline` re-records every gate's findings
and produces unreviewable diffs; surgical edits keep each card's baseline
diff to a few lines. The entry number only shrinks; it disappears when
the family's last `part` directive dies.

## Verification matrix

- Every card: `dart pub get && dart analyze` (clean), targeted tests of the
  touched family, `crap4dart check --baseline` green with the family entry
  shrunk/gone.
- Wave milestone (after W1, W2, W3, each W4 trio, W5 trio): full core gate
  (`dart test` + coverage-equivalent), for app cards
  `flutter test test/goldens` + `scripts/check_goldens.py`.
- The agent NEVER reads the whole monolith: analyzer errors + the card's
  explicit file list + (W4) the coupling artifact slice are the only inputs.
