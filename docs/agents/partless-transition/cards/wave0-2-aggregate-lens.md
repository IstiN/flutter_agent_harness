# Card W0-2 — Enable the aggregate loc lens (core + loc-scope) + baseline

Wave 0 (infra) · tiny · no refactoring · after W0-1 · blocks all W1+
Refs: issue #2546, plan [README](../README.md)

## Goal

`is_aggregate_parts: true` in the core loc configs, with the 6 known
part-group families recorded in `.crap-baseline.json`, CI green. From this
card on, the baseline is the ratchet: entries only down, family entries
disappear as partless cards land.

`flutter_app/crap4dart.yaml` is NOT touched here: there is no app baseline
(owner decision) and the app gate runs plain `check`, so its aggregate flag
flips only in the final app card W5-8, after the app families are partless.

## Scope (exact files)

- `crap4dart.yaml` — `gates.loc.is_aggregate_parts: true` + a comment block
  naming the 6 recorded families and the only-down rule.
- `crap4dart.loc-scope.yaml` — same flag (test/+example/ have zero part
  groups today; the flag future-proofs the scope).
- `.crap-baseline.json` — regenerated.

## Non-goals (hard)

- No `lib/`/`bin/` changes. No decomposition here — the families get
  recorded, not fixed.
- No flutter_app config change.

## Steps

1. `dart pub global activate crap4dart ">=0.32.0 <0.33.0"` (if not active).
2. Set the flag in both configs (check `crap4dart check --help` for the
   exact key spelling/section if the loader rejects it — 0.32 strict loader
   validates unknown keys; the flag lives under `gates.loc`).
3. Record the current violations: `dart pub global run crap4dart check
   --save-baseline` (`--save-baseline` writes `.crap-baseline.json`;
   `--baseline` is the separate check-only mode and never writes).
4. Diff `.crap-baseline.json`: expect exactly 6 NEW loc entries —
   agent_cli 37025, fa_tui 6148, agent_loop 5892, fah 4482, builtin_tools
   4239, cli_config 2880 — and CRAP entries unchanged. If anything else
   moved, STOP and reconcile before committing.
5. Re-run `check --baseline` → exit 0.

## Acceptance

- [ ] Both configs carry `is_aggregate_parts: true`.
- [ ] Baseline diff = the 6 family entries only; committed together with
      the config change (one commit — CI green at this exact point).
- [ ] `check --baseline` green; config comment documents the ratchet rule:
      every following card regenerates the baseline and its family entry
      only shrinks or disappears.
- [ ] Config comment lists the 6 families with their recorded aggregates.

## Verification commands

```bash
dart pub global run crap4dart check --baseline
dart pub global run crap4dart check --config crap4dart.loc-scope.yaml --only loc
git diff --stat  # config yaml ×2 + .crap-baseline.json, nothing else
```
