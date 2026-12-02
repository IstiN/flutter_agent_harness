# gh-2573 plan — remote drive provider seam

## Tasks

- [ ] T1 — Rename gh-2364 transport interface `RemoteDriveProvider` (lib/src/cloud/drive_contract.dart) → `DriveSyncProvider` so the ticket-mandated name is free for the new generic seam. LSP rename; update engine/tests.
  - verify: `dart test test/cloud` green; `dart analyze lib/src/cloud` clean.
- [ ] T2 — Core seam `lib/src/drive/drive_provider.dart`: `RemoteDriveProvider` interface (list/openUpload/download/meta/versions/rename/delete/quota), sealed typed errors (conflict(currentRevision), quotaExceeded(used,limit), graceReadonly, notFound, unauthenticated, tooLarge, transient, invalidResponse), models (DriveItem, DriveQuota, DriveItemVersion, DriveUploadIntent, DriveUploadHandle, DriveListResult). Barrel append (`// ── drive ──` group). UT for error taxonomy.
  - verify: `dart test test/drive` green.
- [ ] T3 — Config: `lib/src/drive/drive_config.dart` `FaDriveConfig` parsed from product.json `drive:` block (provider=="http", baseUrl HTTPS, paths{list,upload,content,meta,versions,rename,delete,quota}, optional fieldNames); `FaProductConfig.driveConfig` + `hasDrive` (featureFlags contains `drive`); malformed → warn + drop (per gh-2567 conventions), secrets rejected. UT: parse ok / malformed warn / flag gating.
  - verify: `dart test test/product test/drive` green.
- [ ] T4 — `lib/src/drive/http_drive_provider.dart` `HttpRemoteDriveProvider`: URL templates from paths, injectable http.Client + tokenProvider, limit/offset pagination (harness-fixed), status→error mapping (401/403→unauthenticated, 409→conflict, 402→quotaExceeded, 404→notFound, 413→tooLarge, grace_readonly→graceReadonly, 5xx/net→transient), two-step server-relay upload (openUpload → PUT stream, sha256 verified server-side, operationId idempotency). Contract-faithful fake backend for tests (WT-1/IT basis).
  - verify: `dart test test/drive` green incl. fake-backend behaviour suite (list/upload/download/rename/delete/quota/conflict/grace-readonly).
- [ ] T5 — flutter_app service `flutter_app/lib/services/drive/`: `DrivePanelController` (local-first entries cache, FIFO outbox, replay on reconnect, stable operationId dedupe, sync-state per entry: unsynced/syncing/synced/conflict/error + offline), provider factory from FaProductConfig.driveConfig + platform http client + injectable token source. IT: auth expiry → unauthenticated surface; offline replay in order, no duplicate bytes; mid-upload quota lapse → quota state, no saved-cloud claim.
  - verify: `flutter test test/drive_panel_controller_test.dart test/drive_http_flows_test.dart` in flutter_app green.
- [ ] T6 — Drive panel UI `flutter_app/lib/ui/widgets/drive_panel.dart` (list/folders, upload, download, delete, quota bar, sync-state chips, conflict both-versions row, offline state + retry) mounted in wide shell as `_WideShellSection.drive` behind `productConfig.hasDrive`, hidden when unset; narrow form factor hidden. RU/EN arb strings. Goldens: empty/list/states/conflict/quota.
  - verify: `flutter test test/goldens/drive_panel_golden_test.dart` green; stock goldens unchanged (`flutter test test/goldens` + `python3 scripts/check_goldens.py --quick`).
- [ ] T7 — Docs (docs/product-cloud.md `drive:` block section + endpoint contract defaults), changelog entry, full verification (core `dart test test/drive test/cloud test/product`, flutter_app drive tests + goldens), REG suite, response.md.
  - verify: full suites green; `git log origin/main..HEAD` shows commits.

## Decisions

- Old gh-2364 interface renamed to `DriveSyncProvider` (its file/role unchanged) — one `RemoteDriveProvider` name in the barrel = the ticket's new seam.
- Feature gate: profile `featureFlags` contains `drive` AND a parseable `drive:` block (`FaProductConfig.hasDrive`). Flat list matches existing profile convention (ticket's `features.drive` reads as "the drive feature in the profile").
- Pagination fixed by harness: `limit` + `offset` query params; response `items` + `hasMore`.
- Upload = server-relay two-step: POST upload (path,size,sha256,baseRevision?,operationId) → response `uploadUrl` (+`uploadId`), PUT bytes to that URL, server verifies sha256; 402/409 possible on either step.
- Error JSON: status-first mapping with optional `error.code`; `grace_readonly` code (or 423) → graceReadonly.
- fieldNames overrides map response/top-level keys only; defaults mirror the harness-documented contract.
- App token: provider takes `tokenProvider` callback; app factory supplies it (injectable for tests). No new credential flows.
- Attach/pick integration is NOT in this card's capability surface (panel only); noted as future slot.

## Open questions

- Exact AIN endpoint contract lives in IstiN/aiin (not in input/) — harness ships documented defaults + fieldNames overrides; AC7 (host product.json + real backend E2E) is host-side, noted in response.md.
