# Card W0-1 — Bump crap4dart pin 0.15 → 0.32 + triage new default gates

Wave 0 (infra) · tiny · no refactoring · blocks W0-2
Refs: issue #2546, plan [README](../README.md)

## Goal

CI activates crap4dart `>=0.32.0 <0.33.0` in both places and the first
0.32 run is green: every new-since-0.15 gate either has no findings on this
tree or is explicitly disabled per repo convention.

## Scope (exact files)

- `.github/workflows/ci.yml` — the two `dart pub global activate crap4dart`
  activations: core quality-gates (~line 2018) and the app-crap-gate job
  (~line 2846). Change `">=0.15.0 <0.16.0"` → `">=0.32.0 <0.33.0"` in BOTH.
  Update the stale version comments next to them (0.14.2/0.15 references)
  to say 0.32.0 and why.
- `crap4dart.yaml` — only if triage requires `enabled: false` entries.

## Non-goals (hard)

- Do NOT touch `gates.loc` settings, baseline, or thresholds.
- Do NOT enable `is_aggregate_parts` (that is W0-2, its own commit/PR).
- Do NOT fix any finding the new gates produce beyond disabling a gate with
  a one-line comment; findings triage is a list in the PR description.

## Steps

1. `dart pub global activate crap4dart ">=0.32.0 <0.33.0"`.
2. `dart pub global run crap4dart check` (core config, whole lib+bin).
   For every NEW gate (0.16..0.32: mutation (opt-in, stays off),
   `implicit_state`, `non_null_assertion`, `collapsible_flow`,
   `string_hazards`, `identical_branches`, `enum_name_contract`,
   `broken_goldens`, `test_assertions`, folder-structure caps,
   scattered/magic constants): record severity + finding count.
   Warning-severity findings: leave as-is. Any ERROR-severity finding:
   add `enabled: false` + comment (repo convention) OR a `--save-baseline`
   pass if the gate supports it — say which in the PR.
   Likely first hits on this tree: `class_size` (the part-group god
   classes hold hundreds of methods) and `folder_structure`
   (`lib/src/cli/` holds ~100 files) — both error-severity by default;
   both are EXACTLY the debt this transition fixes, so disable them in
   this card with a `// TODO(#2546)` comment pointing back here rather
   than trying to satisfy them.
3. `dart pub global run crap4dart check --baseline` — baseline
   `.crap-baseline.json` was produced by 0.15; if entries stopped matching
   (stale fingerprints), regenerate with `--save-baseline` in this same PR
   and eyeball the diff (expect semantically identical entries).
4. `cd flutter_app && dart pub global run crap4dart check` — same triage
   for the app config. Note: `crap_report.json` artifact shape may drift
   (uploaded, not parsed — just confirm the step still exits 0).
5. Both pin edits in ci.yml.

## Acceptance

- [ ] Both ci.yml activations pinned `>=0.32.0 <0.33.0`.
- [ ] `check`, `check --baseline` (core) and `check` (app config) exit 0
      locally under 0.32.
- [ ] PR description lists every new gate: severity, findings, decision
      (pass / `enabled: false` + why / baseline).
- [ ] `scripts/check_crap_guards.py` still passes (README badge ↔ core
      threshold parity — threshold unchanged in this card).
- [ ] No other file changed.

## Verification commands

```bash
dart pub global activate crap4dart ">=0.32.0 <0.33.0"
dart pub global run crap4dart check
dart pub global run crap4dart check --baseline
dart pub global run crap4dart check --config crap4dart.loc-scope.yaml --only loc
(cd flutter_app && dart pub global run crap4dart check)
python3 scripts/check_crap_guards.py
```

CI note (local analyze parity): run `dart pub get` and
`dart pub get --directory=office_addin/dart` before `dart analyze`, or
~70 false office_addin errors appear.
