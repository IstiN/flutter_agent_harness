# gh-2874 plan — HomeKit service-level endpoints

Endpoint = (accessory id, service index/name/type, characteristic type).
Selector shape (fixed, shared with HomeKit Demo v1.2.0): `serviceIndex`
(preferred int), `serviceName` (exact), `serviceType` (exact UUID string).
Host resolves by exact index first, then name, then type; never first-match
when several endpoints match.

## Tasks

- [x] T1 — Dart model + helpers (`flutter_app/lib/services/home_service.dart`):
  add `index` to `HomeServiceInfo`; add optional
  `serviceIndex`/`serviceName`/`serviceType` to `writeCharacteristic`,
  `setPower`, `setBrightness`, `setTargetTemperature` (fake-compatible
  defaults); add pure helpers `resolveHomeService` (index → name → type,
  `ambiguous` lists endpoints, `not_found` on miss), `homeServiceState`
  (per-service power/brightness/hue/saturation/colorTemperature/
  currentPosition/targetPosition/positionState/active/activeIdentifier/
  inputSource/obstruction), validators `homePosition`, `homeHue`,
  `homeSaturation`, `homeColorHex`→(hue,saturation), `homeActiveFlag`,
  HomeKit UUID constants (WindowCovering 0000008C, CurrentPosition
  0000006D, TargetPosition 0000007C, ObstructionDetected 0000008B,
  Active 000000B0, ActiveIdentifier 000000E7, InputSource identifier
  000000CD, Hue 00000013, Saturation 0000002F, ColorTemperature 000000CE).
  verify: `flutter test test/home_service_test.dart` (new UT-1).
- [x] T2 — IO channel (`home_service_io.dart`) parses service `index` and
  sends the selector fields on all four writes; stub (`home_service_stub.dart`)
  signature parity. verify: `flutter test test/home_service_io_test.dart`
  (new UT-2, mock method channel fixtures: two-gang switch, curtain,
  TV+inputs, color light; legacy payload without index still parses).
- [x] T3 — Native `AppDelegate.swift` (`fah/home`): `homeServiceMap` adds
  `index` + per-service state; `homeWriteCharacteristic` accepts
  serviceIndex/serviceName/serviceType, resolves accessory (existing
  name/room narrowing kept) then service then characteristic; errors
  `not_found` / `ambiguous` (endpoint list) / `unsupported`; setPower maps
  PowerState, falls back to Active for Television services; channel
  registration forwards the new args on writeCharacteristic/setPower/
  setBrightness/setTargetTemperature. verify: `swiftc -parse` syntax gate
  (no HomeKit SDK on the Linux runner — full compile/XCTest is a stated
  concern) + Dart routing UTs.
- [x] T4 — JS bridge (`js_app_engine_bridges.dart`): accessory map includes
  service `index` + endpoint `state`; `write`/`setPower`/`setBrightness`/
  `setTemperature` pass serviceIndex/serviceName/serviceType through;
  legacy `homekit.*` aliases untouched. verify: extend
  `flutter_app/test/apps/js_app_engine_test.dart` (IT-1 fake HomeApi
  records selectors; selector-less legacy call still lands).
- [x] T5 — Agent tools (`home_tool.dart`): `home_devices` renders every
  controllable endpoint (one line per service with selector ids, e.g.
  `Left (idx 0, switch) — off`); power tools + `home_set` accept `service`
  (alias of serviceName), `serviceIndex`, `serviceName`, `serviceType`;
  resolution via `resolveHomeService` — ambiguous error lists all
  endpoints (serviceIndex + serviceName + serviceType), never first-match;
  `home_set` adds `position` (0–100 clamp+reject), `hue`+`saturation`
  (0–360 / 0–100, paired; `color` hex accepted), `active` (TV), `input`
  (writes Television ActiveIdentifier); validation: exactly one control
  target per call, hue+saturation being the one allowed pair.
  verify: extend `flutter_app/test/home_tool_test.dart` (UT-3).
- [x] T6 — Docs + skill: `docs/js-system-apis.md` (selector contract +
  examples), `docs/agents/system-integrations.md`,
  `docs/agents/flutter-app-subsystems.md`, `prompts/skills/js-apps/SKILL.md`;
  regenerate prompts (`dart run scripts/gen_prompts.dart`).
  verify: `dart run scripts/gen_prompts.dart` no drift +
  `dart test test/prompts/prompts_sync_test.dart`.
- [ ] T7 — Full verification on the final revision: `flutter analyze` in
  flutter_app (clean), targeted flutter tests (home_service*, home_tool,
  js_app_engine) green, repo `dart test` untouched suites unaffected by
  scoped change (SDK lib/ untouched).

## Decisions

- Color input: `hue` (0–360) + `saturation` (0–100) explicit; optional
  `color` hex (`#rrggbb`) converted to HSV — all documented in
  SKILL.md + js-system-apis.md + tool description.
- Multi-endpoint accessory without selector: fail closed with `ambiguous`
  listing every endpoint (per the card default); single-service legacy
  calls stay green (no selector → the single service).
- TV input selection writes Television `ActiveIdentifier` (HomeKit
  canonical); InputSource `TargetVisibilityState` untouched.
- `HomeApi` keeps `writeCharacteristic` as the generic escape hatch (no
  new endpoint methods — fewer fake churn, same capability via selector +
  explicit HomeKit type).
- `service` (tool arg) is accepted as an alias of `serviceName`;
  `serviceIndex` documented as canonical.

## Open questions

- Native XCTest coverage: the repo has no iOS test target; the Swift
  routing logic is syntax-gated here (`swiftc -parse`) and behaviorally
  covered from Dart via fixtures + the shared decision contract; flagged
  in outputs/concerns.md.
- HomeKit Demo widget (fa_widgets repo) is tracked by its parent card;
  this leg ships the host contract it already speaks (serviceIndex/
  serviceName/serviceType).
