# gh-2620 plan — Rail → panels: SVG rail icons + dock panels (panel API)

Core scope of the card: PanelHost/Registry + docks (left/right, single-panel
fallback) + JSR apps in panels + `app` rail entries + validated SVG rail icons
+ `jsr.fa.panels.*` permission-gated API + geometry persistence + `open_app`
dock arg. FlutterPanelApp ships as the contract (registry + fixture), embed
wiring stays AIN-driven (second tier).

## Tasks

- [x] **T1 — SDK SVG icon validator.** `lib/src/product/fa_product_svg_icon.dart`:
      pure-Dart sanitize/validate (well-formed XML, root `<svg>`, viewBox
      ≤ 64×64, ≤ 64 KiB source, ≤ 2 000 nodes, inline data-URI ≤ 4 KiB,
      reject `script`/`foreignObject` elements, `on*` attributes, external
      `href`/`src`, `<!ENTITY>`/DOCTYPE) each with a distinct reason.
      verify: `dart test test/product/fa_product_svg_icon_test.dart` —
      UT-ICON-1 (positive per rule) + UT-ICON-2 (rejection per rule).
- [x] **T2 — SDK config parsing.** `FaProductRailApp` rail entry
      (`{type: app, id, dock: left|right|auto, icon: name|{svg}}`),
      `flutterApps: [{id, entry, title, icon, docks, permissions}]`,
      `panels: "single"` mode, E4 duplicate-app-id first-wins warning.
      verify: `dart test test/product/fa_product_config_test.dart` — UT-REG-1.
- [x] **T3 — Builder staging.** `scripts/build_product_web.dart`: resolve
      `{svg: path}` against the profile dir, run the validator with the
      build budgets, embed the sanitized inline source; emit rail app
      entries + flutterApps + panels mode; malformed SVG fails the build
      with the reason (AC2).
      verify: `dart test test/scripts/build_product_web_test.dart` — IT-STAGE-1.
- [x] **T4 — PanelRegistry + PanelStore.** `flutter_app/lib/panels/`:
      state machine (open/close/toggle/swap, I1 chat-min clamp, I2
      single-panel mode at ≤1080px or `panels:"single"`), geometry persisted
      per app id (`panels_state.json` in the service env).
      verify: `flutter test test/panels/panel_registry_test.dart` — UT-DOCK-1.
- [x] **T5 — PanelApp contract.** `panel_app.dart`: mount/resize/unmount;
      `JsrPanelApp` (existing JsAppView wiring), `FlutterPanelApp`
      (build-registered WidgetBuilder via `FlutterPanelApps` registry —
      no runtime install path, I3) + fixture clock app.
      verify: `flutter test test/panels/flutter_panel_app_test.dart` —
      IT-FLUTTERAPP-1 (mount/unmount/theme, absent from installer).
- [x] **T6 — PanelHost widget.** Dock slot card: header (swap ⇄, collapse,
      close ✕), resize handle, error containment (app-error slate stays in
      the panel), hosts a mounted PanelApp.
      verify: `flutter test test/panels/panel_host_test.dart` +
      golden registration in `test/goldens/`.
- [x] **T7 — Shell integration.** Left/right dock slots in the wide body
      row (stock renders none), rail `app` rows with SVG/Material icon +
      toggle, last-wins displacement vs the right presentation slot, E1
      center-instance close, sign-out closes JSR panels (AC9), stock
      identity guard.
      verify: `flutter test test/wide_layout_shell_panels_rail_test.dart` + REG stock test.
- [x] **T8 — jsr.fa.panels bridge.** `AppPermissions.panels` (default
      denied), engine handlers open/close/dock/isOpen gated on it, host
      seam installed by the shell, typed rejection shape.
      verify: `flutter test test/apps/js_app_engine_panels_bridge_test.dart` — IT-API-1.
- [x] **T9 — open_app dock arg.** Optional `dock` enum on the tool; wide
      shell opens the app in the requested dock; narrow ignores it.
      verify: `flutter test flutter_app/test/apps/open_app_dock_test.dart` (or extend existing).
- [ ] **T10 — Full verification + close-out.** format/analyze clean, root
      `dart test`, flutter_app targeted suites + goldens for the new UI,
      REG stock/center guards, plan close-out, response.md.
      verify: full suites green.

## Decisions

- OQ-1 single instance: one instance per app, last dock wins — a
  right-docked gh-2620 panel displaces a docked right presentation app and
  vice versa; opening a panel for an app already docked toggles it closed.
- I2 single-panel threshold: reuse the shell's existing 1080px
  floating-panel breakpoint; `panels: "single"` forces it regardless.
- Icons: profile-declared inline SVG ≤ 4 KiB; staged file sources ≤ 64 KiB /
  2 000 nodes. The emitted profile always carries the sanitized inline
  source (I4: the runtime only ever sees validated bytes; it re-validates
  defensively with the same validator).
- SVG rendering: `flutter_svg` (already a direct flutter_app dependency).
- Geometry persistence: `panels_state.json` via the service env (per-app-id
  map: dock, width, collapsed); env is account-scoped, giving the AC9 fence.
- E4: first rail entry for an app id wins; later duplicates warn at parse
  (build-visible) and drop.
- Right-dock presentation displacement funnels through the registry so
  `jsr.fa.panels.isOpen` stays truthful for both open paths.

## Open questions

- OQ-2 (AIN first consumers) — owner-driven, out of this leg.
- OQ-3 (link entries docking) — not implemented (links stay external).
- Full `entry` symbol validation in the builder lands with the AIN module
  wiring; this leg validates the declared entry shape only.
