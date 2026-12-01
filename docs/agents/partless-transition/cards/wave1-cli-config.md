# Card W1-1 — cli_config.dart partless (pilot)

Wave 1 · tiny · 2 files · after W0-2
Family: `lib/src/cli/cli_config.dart` (aggregate 2880, part `config_save_merge.dart` 313)
Recipe: [README §Why this is mechanical](../README.md) — read it first.

## Goal

Zero `part` directives in the family; both files are real libraries; parent
keeps its public API (barrel exports `cli_config.dart` with a `show`
clause — the export set must not change).

## Scope (exact files)

- `lib/src/cli/cli_config.dart` (parent, 2567 lines)
- `lib/src/cli/config_save_merge.dart` (313 lines)

Known cross-file privates (measured, `coupling.dart`):

- parent → used in part: `_serializedConfigWrite`, `_dropTopLevelBlocks`,
  `_atomicConfigWrite`, `_mergeWithOnDisk`
- part → used in parent: `_projectSaveSections`, `_topLevelYamlBlock`,
  `_topLevelYamlBlocks`, `_dropTopLevelBlocks`, `_saveChangedProjectSections`,
  `_serializedConfigWrite`, `_atomicConfigWrite`
- NOTE: `_dropTopLevelBlocks` exists in BOTH files (two distinct private
  functions). Promote each to public where it is used across the boundary;
  same-named publics in two libraries are legal — fix only what the
  analyzer flags.

## Steps

1. `config_save_merge.dart`: drop `part of`; add the import block (start
   from the parent's imports; analyzer prunes). Promote the 8 listed
   privates (drop `_`, add `@internal` where `package:meta` import is
   acceptable, else plain public + `/// Internal` doc).
2. Parent: drop the `part` directive; add `import 'config_save_merge.dart';`
   plus promotions for the symbols it uses from the part.
3. Parent: if the part declares any public top-level names, append
   `export 'config_save_merge.dart';` (with `show` of those names if the
   analyzer reports an export collision).
4. `dart analyze` → fix → repeat until clean.
5. Regenerate baseline; the `cli_config` family entry must disappear.

## Acceptance

- [ ] No `part`/`part of` in either file; aggregate lens sees no group.
- [ ] Baseline regenerated: cli_config entry GONE, other entries untouched.
- [ ] `dart analyze` clean; targeted tests green
      (`dart test test/cli -n "config"`, widen to `test/cli` if red).
- [ ] Barrel export line for `cli_config.dart` unchanged.
- [ ] Diff is moves/renames/imports only — `git diff --word-diff` spot
      check shows no logic edits.

## Verification commands

```bash
dart pub get && dart pub get --directory=office_addin/dart && dart analyze
dart test test/cli --plain-name "config"   # targeted slice
dart pub global run crap4dart check --baseline
grep -rn "part " lib/src/cli/cli_config.dart lib/src/cli/config_save_merge.dart || echo OK
```
