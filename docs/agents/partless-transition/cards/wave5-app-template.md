# Card W5 template — flutter_app family partless

Wave 5 · app track · after W0-2, parallel with core waves (disjoint trees)
Per-family instances of this template: W5-1..3 (agent_service),
W5-4 (wide_layout_shell), W5-5 (settings), W5-6 (onboarding_screen),
W5-7 (sandbox_builtins + wasm_shell), W5-8 (final flag flip).
Recipe: [README §Why this is mechanical](../README.md) — read it first.

## Per-family parameters

| card | parent | parts | aggregate | max part | UI? goldens? |
|---|---|---:|---:|---:|---|
| W5-1..3 | `flutter_app/lib/services/agent_service.dart` (2678) | 20 | 7356 | 2678 | no (service) |
| W5-4 | `flutter_app/lib/ui/widgets/wide_layout_shell.dart` (1775) | 13 | 4594 | 1775 | YES |
| W5-5 | `flutter_app/lib/ui/screens/settings.dart` (1857) | 6 | 4469 | 1857 | YES |
| W5-6 | `flutter_app/lib/ui/screens/onboarding_screen.dart` (2597) | 2 | 4378 | 2597 | YES |
| W5-7a | `flutter_app/lib/sandbox/sandbox_builtins.dart` (2676) | 4 | 3950 | 2676 | no |
| W5-7b | `flutter_app/lib/sandbox/wasm_shell.dart` (1245) | 8 | 3565 | 1245 | no |

Fill these in when instantiating: the exact part-file list
(`grep "^part " <parent>`), the cluster split for 20/13-part families
(one card ≤ ~3k diff lines; split by part names, sequential PRs), and the
targeted test paths (`flutter_app/test/...` — mirror the lib path).

## Steps (same recipe as core)

Promotion note (W5-1a finding, binding for all app cards): `@internal`
(package:meta) is INVALID in flutter_app — `invalid_internal_annotation`
fires on every site (the app package's public API is not gated by a
lib/src namespace). App cards therefore promote PUBLIC + one-line `///`
doc directly, without meta imports. Collision discipline: a promoted
backing field must never silently re-route a facade read through a
subclass (e.g. `_providerRegistry` became `bootProviderRegistry`);
disambiguate shadowed locals with `this.`.

1. Per part, analyzer-driven: drop `part of`, build imports, promote
   cross-boundary privates.
2. Parent last: drop `part`s, import + `export` public names.
3. `cd flutter_app && flutter analyze` → fix → repeat.

## UI-card extra obligations (goldens are MANDATORY, not optional)

For W5-4/5/6 (and any card touching `flutter_app/lib/ui/**`):
- Golden coverage FIRST: if the moved widgets lack golden coverage, add
  goldens before moving (docs/agents/golden-tests.md rules: real fonts via
  `ensureGoldenFonts`, frames 1280x800 + 390x844, determinism).
- `flutter test test/goldens` green + `python3 scripts/check_goldens.py`
  (orphan snapshots hard-fail).
- Eyes on pixels after `--update-goldens` IF (and only if) goldens changed
  — moves/renames must NOT change pixels; a golden diff = STOP and
  reconcile (it means behavior changed).

## Acceptance (all instances)

- [ ] Zero `part`/`part of` in the family.
- [ ] `flutter analyze` clean (flutter_app scope).
- [ ] Targeted `flutter test <family tests>` green; UI cards: goldens
      green, zero pixel drift.
- [ ] Public API of the parent unchanged (screens/widgets still resolved
      by their importers).
- [ ] Moves/renames/visibility only.

## W5-8 (final, whole track done)

Flip `is_aggregate_parts: true` in `flutter_app/crap4dart.yaml`.
Owner decision: NO baseline file — the flag lands only when every app
family is already partless, so plain `check` is green. One-line config
diff + comment, nothing else.
