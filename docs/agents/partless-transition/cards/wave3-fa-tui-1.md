# Card W3-1 — fa_tui.dart partless, view cluster (1/2)

Wave 3 · medium · 11 files · after W0-2 · parallel with W1/W2 (disjoint)
Family: `lib/src/cli/fa_tui.dart` (aggregate 6148, 23 parts, 255 cross refs) — card 1 of 2
Recipe: [README §Why this is mechanical](../README.md) — read it first.

The family splits into TWO sequential cards to keep diffs small: this card
converts the VIEW cluster; W3-2 converts the state/dispatch cluster. The
parent keeps `part` directives for not-yet-converted parts until W3-2 —
the aggregate stays >2800 between the cards, which is FINE (baseline).
Only W3-2 (family complete) removes the baseline entry.

## Scope (exact files) — view cluster

Parent `lib/src/cli/fa_tui.dart` (1696, mostly the FaTui class) + these
parts stay PARTS in this card → become libraries:

| part | lines |
|---|---:|
| fa_tui_rows.dart | 543 |
| fa_tui_viewport.dart | 403 |
| fa_tui_render.dart | 188 |
| fa_tui_composer.dart | 619 |
| fa_tui_composer_wrap.dart | 143 |
| fa_tui_keys.dart | 468 |
| fa_tui_mouse.dart | 164 |
| fa_tui_paste.dart | 213 |
| fa_tui_picker.dart | 205 |
| fa_tui_slash_menu.dart | 161 |

## Mechanic (cluster conversion)

Extensions on `FaTui` that touch PRIVATE members of the class cannot live
outside the class's library. The honest options, in order of preference:

1. The extension only uses public members → move as-is.
2. The extension uses privates → promote those members on `FaTui` to
   `@internal` (getter/setter/method — the owner explicitly accepts public
   accessors; "в идеале скрыть, не выходит — паблик").
3. A private helper top-level function used by several converted parts →
   `@internal` in ONE canonical converted file, imported by the others.

Do NOT redesign FaTui into composition in this transition — accessors are
enough.

## Steps

1. Per part, analyzer-driven. Most privates crossing here are FaTui
   members — promote on the class with `@internal`.
2. Parent: drop the 10 `part` lines one by one (as each part converts),
   keep the remaining 12; import + `export` converted parts' public names.
3. `dart analyze` → fix → repeat.
4. Baseline: agent_cli/other entries untouched; the `fa_tui` entry SHRINKS
   (aggregate drops by ~3.0k). Regenerate and confirm strictly smaller.

## Acceptance

- [ ] View cluster = 10 real libraries; state cluster still parts.
- [ ] Baseline regenerated: fa_tui entry strictly smaller (~6148 → ~3150);
      no other entry moved.
- [ ] `dart analyze` clean; targeted tests green: `dart test test/cli -n tui`
      (widen to `test/cli` if red). Do NOT run the TUI visual PTY suite
      locally (host-locked, slow) — it runs in CI.
- [ ] Moves/renames/visibility only; FaTui not restructured.

## Verification commands

```bash
dart pub get && dart pub get --directory=office_addin/dart && dart analyze
dart test test/cli --plain-name tui --concurrency=8
dart pub global run crap4dart check --baseline
grep -c "^part " lib/src/cli/fa_tui.dart   # expect 12 after this card
```
