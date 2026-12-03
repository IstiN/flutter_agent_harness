# gh-2608 plan — Fa web app loads JSR extensions

## T1 — SDK seam: product trust source + read-only store interface + host unloadAll
- [x] what: `ExtTrustSource.product` in `lib/src/js_ext/trust.dart`; the one exhaustive switch in `lib/src/cli/ext_cli.dart` gets a typed `product` arm (no CLI behavior change); `abstract class ExtStore` (read-only `list`/`find`) in `extension_store.dart`, `ExtensionStore implements ExtStore`; `JsExtensionHost.store` widens to `ExtStore`; `JsExtensionHost.unloadAll()` teardown (unregister drives + dispose engines, idempotent).
- verify: `dart analyze lib bin` clean; `dart test test/js_ext test/cli` green.

## T2 — builder `--ext` input
- [x] what: repeatable `--ext <dir>` in `scripts/build_product_web.dart` (requires `--profile`); validate every manifest with `ExtensionManifest.fromJson` before any output (validate-only fails identically); duplicate manifest names fail; byte-scan staged source files for `bearer ` / `eyJ…` token shapes (violation fails); stage byte-copies under `ext/<name>/` (recursive, sorted), derive per-ext `trust.json` (`ExtTrustSource.product`, `sourceRef` = productId, `contentSha256` = extContentHash over staged files, caps = manifest snapshot), write `ext/ext_manifest.json` index; without `--ext` the output stays byte-identical.
- verify: `dart test test/scripts/build_product_web_test.dart` green (UT-build-1..4, duplicate-name, malformed manifest, validate-only, stock golden).

## T3 — web ExtensionStore (read-only) + caps subset check
- [x] what: `extCapabilitiesWithin(granted, manifest)` in `lib/src/js_ext/trust.dart` (⊆ check, drive-absent==false semantics); `flutter_app/lib/services/ext/web_ext_store.dart` — `WebExtStore implements ExtStore`, reads `ext/ext_manifest.json` + `ext/<name>/{manifest.json,main.js,trust.json}` through an injected asset reader; trust ⊋ manifest → excluded with a logged reason; trust.json missing/unreadable → tombstone (null trust); NO write methods (AC8 compile-time); `ext_asset_reader_{web,stub}.dart` conditional fetch reader.
- verify: `dart test test/js_ext/trust_test.dart`; `cd flutter_app && flutter test test/services/ext/web_ext_store_test.dart` (UT-store-1 shape, staged list, gated/mismatch, missing trust).

## T4 — boot wiring + teardown
- [x] what: `AppExtensionService` accepts an injected `ExtStore` (field widens, fs accessor preserved); `flutter_app/lib/services/ext/extension_boot.dart` — web-only boot loader (non-stock products, non-fatal typed failures, `ExtPlatformTag.web`) + process holder with `unload()`; `FaAppBoot._runStages` fires it after routes mount (off the boot critical path); web pagehide → unload (best-effort); drive controller warmup cleared on null result so the slot re-resolves after `ExtLoadReport` (E3).
- verify: `cd flutter_app && flutter test test/services/ext/extension_boot_test.dart test/services/ext/app_extension_service_test.dart` (IT-boot-1/2/3, IT-teardown-1); wide-shell drive test.

## T5 — full gates + REG
- [ ] what: format + analyze; SDK `dart test`; app `flutter test test/`; confirm CLI/desktop REG (`fa ext install`, bundled, `bootstrap.yaml` tests) unchanged-green.
- verify: `dart test` green; `cd flutter_app && flutter test` green; `dart format --output=none --set-exit-if-changed` clean.

## Decisions
- **AC5 semantics**: a staged `trust.json` whose capabilities exceed the manifest is REJECTED at load (the record is dropped with a logged reason and the extension is excluded from the load report) — the invariant text says "rejected at load by comparing against the manifest"; the drive gate keeps its manifest check as defense in depth.
- **AC6 semantics**: missing/unreadable `trust.json` → tombstone (`trust: null`), so the host tombstone-skips with reason `untrusted` — drives never happen, boot unaffected.
- **`--ext` requires `--profile`**: extensions are product-sourced trust; stock builds cannot ship them (and stock output stays byte-identical).
- **Boot timing**: the extension load runs after routes mount, unawaited — products without extensions keep the exact boot sequence (no blocking; the only touch is one background asset GET for `ext/ext_manifest.json`, which 404s when nothing is staged; no FS writes ever — the web store is read-only).
- **Index shape**: `{"schemaVersion": 1, "extensions": [{"name", "version"}]}` at `ext/ext_manifest.json`.
- **Web store scope**: staged extensions report `ExtStoreScope.project` with dir `ext/<name>` (the product build root acts as the web shell's project root).
- **Teardown**: `JsExtensionHost.unloadAll()` added as the ticket-named teardown (delegates to the existing dispose: unregisters every drive provider + disposes engines); the boot holder exposes `unload()` and the web boot best-effort-invokes it on pagehide.

## Open questions
- None blocking. AC3's "no network" is implemented as "no boot-path network and no writes": the background index probe is unavoidable without changing profile emission (non-goal) or staging an always-present index (violates AC1 byte-identity).
