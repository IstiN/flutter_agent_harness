# Card W3-2 — fa_tui.dart partless, state cluster (2/2) — family complete

Wave 3 · medium · 13 files · after W3-1 · blocks fa_tui baseline removal
Family: `lib/src/cli/fa_tui.dart` — remaining aggregate ~3150, 12 parts + parent
Recipe: [README §Why this is mechanical](../README.md) — read it first.

## Scope (exact files) — state/dispatch cluster

Parent + remaining parts → all become libraries:

| part | lines |
|---|---:|
| fa_tui_dispatch.dart | 303 |
| fa_tui_messages.dart | 233 |
| fa_tui_busy.dart | 135 |
| fa_tui_interrupt.dart | 120 |
| fa_tui_heartbeat.dart | 56 |
| fa_tui_callbacks.dart | 137 |
| fa_tui_controller_io.dart | 139 |
| fa_tui_actions.dart | 30 |
| fa_tui_theme_swap.dart | 52 |
| fa_tui_subagent_board.dart | 50 |
| fa_tui_hub.dart | 48 |
| fa_tui_kaomoji.dart | 42 |

## Steps

1. Per part, analyzer-driven (README recipe + W3-1 visibility rules).
   State-cluster parts lean on FaTui private fields (buffers, flags) —
   expect a wider accessor surface than W3-1; still `@internal`-first.
2. Parent: drop the last 12 `part` lines, import + export the public
   surface of all 22 converted libraries.
3. `dart analyze` → fix → repeat.
4. Regenerate baseline: `fa_tui` family entry GONE.

## Acceptance

- [ ] Zero `part`/`part of` in the family; parent is facade only.
- [ ] Baseline: fa_tui entry GONE; no other entry moved.
- [ ] `dart analyze` clean; `dart test test/cli --plain-name tui` green.
- [ ] Public FaTui API unchanged (tests keep importing fa_tui.dart).
- [ ] Moves/renames/visibility only.

## Verification commands

```bash
dart pub get && dart pub get --directory=office_addin/dart && dart analyze
dart test test/cli --plain-name tui --concurrency=8
dart pub global run crap4dart check --baseline
grep -c "^part " lib/src/cli/fa_tui.dart || echo "0 parts OK"
```
