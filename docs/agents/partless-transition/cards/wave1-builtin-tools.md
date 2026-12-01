# Card W1-2 — builtin_tools.dart partless

Wave 1 · small · 9 files · after W0-2 · parallel with W1-1 (disjoint files)
Family: `lib/src/tools/builtin_tools.dart` (aggregate 4239, 8 parts, 29 cross refs)
Recipe: [README §Why this is mechanical](../README.md) — read it first.

## Goal

All 8 parts become real libraries; parent stays the registry + facade;
barrel export of `builtin_tools.dart` unchanged. Lowest-coupling family
(29 refs) — second pilot proving the recipe.

## Scope (exact files)

Parent `lib/src/tools/builtin_tools.dart` (248) + parts (in `lib/src/tools/`):

| part | lines |
|---|---:|
| builtin_tools_bash.dart | 1605 |
| builtin_tools_read.dart | 1328 |
| builtin_tools_write_edit.dart | 374 |
| builtin_tools_read_archive.dart | 192 |
| builtin_tools_read_sqlite.dart | 189 |
| builtin_tools_truncate.dart | 136 |
| builtin_tools_ls.dart | 132 |
| builtin_tools_image.dart | 35 |

## Steps

Per part (analyzer-driven loop, one part at a time, parent last):

1. Part: drop `part of`, build its import block (start from parent's
   imports), promote cross-boundary privates (`@internal` first).
2. After ALL 8 parts are libraries: parent drops the 8 `part` directives,
   imports the 8 libraries, appends `export '<part>.dart';` for each part
   that declares public top-level names (show/hide on collision).
3. Remove parent imports that became unused (analyzer lists them).
4. `dart analyze` → fix → repeat.
5. Regenerate baseline: `builtin_tools` family entry GONE.

## Acceptance

- [ ] No `part`/`part of` anywhere in the family.
- [ ] Baseline regenerated: builtin_tools entry GONE, others untouched.
- [ ] `dart analyze` clean; targeted tests green: `dart test test/tools`
      (bash/read tool suites live there).
- [ ] Public tool API unchanged: every public name the barrel exported
      before is still exported after (diff the barrel-facing surface with
      `dart doc --dry-run`? No — grep the barrel export + analyzer).
- [ ] Moves/renames only; no logic edits.

## Verification commands

```bash
dart pub get && dart pub get --directory=office_addin/dart && dart analyze
dart test test/tools --concurrency=8
dart pub global run crap4dart check --baseline
grep -c "^part " lib/src/tools/builtin_tools.dart || echo "0 parts OK"
```
