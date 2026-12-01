# Card W2-2 — bin/fah.dart partless (CLI entry)

Wave 2 · medium · 11 files · after W0-2 · parallel with W1/W2-1 (disjoint)
Family: `bin/fah.dart` (aggregate 4482, 10 parts, 94 cross refs)
Recipe: [README §Why this is mechanical](../README.md) — read it first.

## Goal

The `fa` CLI entry becomes 11 real libraries: `main()` dispatch in the
parent, each command router its own library. No barrel constraints (bin/),
but sibling bin libraries that import `fah.dart` must keep working — keep
the parent's public surface unchanged.

## Scope (exact files)

Parent `bin/fah.dart` (287) + parts (in `bin/`):

| part | lines | content |
|---|---:|---|
| fah_runapp.dart | 2363 | `_runApp`, slash/update handlers — biggest, do FIRST or LAST as one unit |
| fah_io.dart | 520 | `_runSessionInfoVerb` |
| fah_util.dart | 251 | `_headlessRun`, `_fahPluginTeardown` globals |
| fah_trajectory.dart | 299 | `_runTrajectoryCommand` |
| fah_connector.dart | 175 | `_runConnectorCommand/_runConnectorDaemon` |
| fah_model.dart | 167 | model command |
| fah_network.dart | 134 | `_runNetworkCommand` |
| fah_wire_host.dart | 132 | `_runWireServeHost` |
| fah_console_cp.dart | 130 | console codepage |
| fah_import.dart | 41 | `_runImportCommand` |

## Steps

1. Per part, analyzer-driven (README recipe). The parts share fah.dart's
   globals (e.g. `_headlessRun`) — promote shared globals to public in ONE
   canonical file (fah_util.dart) and import from the rest.
2. Parent last: drop `part`s, import, re-export any public decls the parts
   add (likely few — parts are mostly `_`-prefixed routers).
3. `dart analyze` → fix → repeat (bin/ compiles with the same root package).
4. Regenerate baseline: `bin/fah.dart` family entry GONE.

## Acceptance

- [ ] No `part`/`part of` in bin/fah*.dart; `fa --help` still works:
      `dart run bin/fah.dart --help` exits 0 (smoke, not a test suite).
- [ ] Baseline: fah entry GONE.
- [ ] `dart analyze` clean (with office_addin pub get — README note).
- [ ] Targeted tests green: `dart test test/cli` entry-point suites +
      `dart test test -n "headless"` smoke slice.
- [ ] Moves/renames only.

## Verification commands

```bash
dart pub get && dart pub get --directory=office_addin/dart && dart analyze
dart run bin/fah.dart --help >/dev/null && echo SMOKE_OK
dart test test/cli --concurrency=8
dart pub global run crap4dart check --baseline
```
