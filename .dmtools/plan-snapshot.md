# gh-2589 — JS drive seam (jsr.ext.drives.registerProvider + per-call session token)

Design: drive registration rides the existing buffered-commit path
(tools/hooks/slash/flows pattern); the host is the drive descriptor's single
validator via `JsrDriveBridge`; tokens are injected per call in
`JsrBridgeRemoteDriveProvider._call` and redacted from every error text.

- [x] **T1 — ExtCapabilities.drive + trust surface.** `drive` bool field in
  `ExtCapabilities` (parse/toJson/==/hashCode), `has('drive')` in the host
  bridge, `drive:` line in `ExtTrustRequest.humanSummary()`.
  verify: `dart test test/js_ext/ext_manifest_test.dart test/js_ext/trust_test.dart`
  (new UT-cap-1/2 + AC9 cases pass).
- [x] **T2 — `jsr.ext.drives` bootstrap namespace.** In `kExtBootstrapCoreJs`:
  `__extCaps`-gated `drives.registerProvider({id, capabilities?, methods})`
  (methods → handles via `bind`), `registrations.drives`, `__extCommit()`
  emits `drives: [{id, capabilities, methods:{name→handle}}]`. Update
  parity contract payload (`drives: []`) + structural tests; add a node
  behavior suite for the real bootstrap JS (gate absent/present, handle
  binding, commit payload).
  verify: `dart test test/js_ext/ext_bootstrap_js_test.dart test/js_ext/parity_fake_test.dart`
  and `node --test test/js_ext/node/ext_bootstrap_drives_test.mjs`.
- [x] **T3 — commit protocol: `ExtCommit.drives`.** `ExtDriveDef` (raw
  descriptor passthrough) + lenient list parse in `parseExtCommit`
  (entries are never parse-rejected — the bridge stays the single validator
  and logs rejections).
  verify: `dart test test/js_ext/ext_protocol_test.dart`.
- [x] **T4 — host wiring.** `JsExtensionHost.driveBridge` (nullable DI);
  per-extension bootstrap prepends `globalThis.__extCaps = {drive: true}`
  only when the manifest declares `capabilities.drive` (namespace gate);
  `driveRegister` step: capability gate → handle-table shape check →
  `JsrDriveBridge.registerProvider(extensionId, descriptor, invoke →
  __extInvoke(handle, args))`; disable → `unregisterExtension`, enable →
  re-register, dispose → unregister all. Rejections logged, never fatal.
  verify: `dart test test/js_ext/extension_host_test.dart test/js_ext/drive_seam_test.dart`.
- [x] **T5 — per-call token injection.** `_call` resolves
  `await connectionToken()` before EVERY invoke and injects
  `args.sessionToken` (null when no credentials); token bytes redacted from
  transient-error messages and envelope-derived error text (E5/E6).
  verify: `dart test test/drive/jsr_drive_bridge_test.dart` (AC4, E3, E5,
  E6, byte-scan).
- [x] **T6 — IT suite `test/js_ext/drive_seam_test.dart`.** Real
  `JsExtensionHost` + real `JsrDriveBridge` over `FakeJsrRuntime`: AC1
  granted registration, AC2 ungranted rejection log, AC3 two-connection
  interleaving, AC4 null token, AC5 byte-scan (commit payload + logs),
  AC6 unload → disabled-with-reason, AC7 four malformed descriptors keep
  the extension alive, AC8 error-code envelopes → typed errors via the JS
  path, AC10 handle-table integrity (tools/slash/flows unaffected).
  verify: `dart test test/js_ext/drive_seam_test.dart`.
- [ ] **T7 — full suite + REG-dart.** Whole `dart test` run green (qjs
  integration suites skip cleanly without qjs); existing Dart-side
  `ExampleDriveExtension` tests untouched and passing.
  verify: `dart test` exit 0.

## Decisions (additions)
- The app's `AppExtensionService` wires its host to `appDriveBridge`
  (injectable param, default the app bridge) — the web-shell half of the
  host wiring; REG covered by flutter_app app_extension_service tests.

## Decisions
- Registration rides the commit buffer (one message: `__extCommit()`), not a
  live `drives.register` bridge call — matches the buffered-registration
  invariant every other namespace follows; the host synthesizes
  `{extensionId, descriptor}` (the `driveRegister` step).
- Namespace gate: host prepends `globalThis.__extCaps = {drive: true}` to the
  bootstrap ONLY for extensions whose manifest declares `capabilities.drive`
  (trust is already established before load); the core reads `g.__extCaps`
  when the namespace is built. Defense in depth: the host re-checks the
  capability at registration regardless of the JS-side flag.
- `ExtDriveDef` carries the RAW descriptor; `parseExtCommit` only checks the
  container shape, so every malformed descriptor reaches the bridge and is
  rejected with the bridge's own messages (AC7) while the extension keeps
  running.
- Capability-gate rejection (AC2) logs `drive capability not granted` at the
  host (the bridge never sees it), naming the extension id.

## Open questions
- None blocking. AIN envelope fixtures: the ticket enumerates the known
  codes; fixtures are built from the bridge's own documented mapping
  (`_errorFromKnownCode`) — no external data needed.
