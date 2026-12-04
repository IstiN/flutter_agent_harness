# gh-2618 plan — Files = Drive: lazy cross-device sync (v1)

Goal: the sandbox syncs through `DriveSyncEngine` in a new lazy (on-demand)
mode — placeholders record remote files without downloading; `hydrate()`
fetches bytes on demand; writes inside the mount scope enqueue uploads.

## Tasks

- [x] **T1 — Lazy mode + placeholders in the engine** (`lib/src/cloud/drive_contract.dart`, `drive_sync_engine.dart`, `drive_sync_store.dart`)
  - what: `DriveSyncMode {eager, lazy}` (engine default **eager** keeps REG-EAGER-1 byte-identical; products pass lazy). `DriveFileState` gains `contentLocal`, `size`, `modifiedAt`, `mime`, `lastHydratedAt` (optional, backward-compatible JSON). New statuses `cloudOnly`, `tooLargeForDrive`. Lazy `pull` records placeholders with zero `provider.download` calls (I2); dirty+remote-change → conflict as today; remote delete of a clean placeholder drops the entry. `hydrate(scope, identity, path)`: download → `_validateDownloadHash` → write-through inner env → `contentLocal=true`, `lastHydratedAt`, status synced; single-flight per path (E7); typed `DriveProviderException` on failure (I1), never an empty file. `evictToBudget(scope, identity, budgetBytes)`: LRU over hydrated files by `lastHydratedAt`, only `synced`+`!dirty` eligible (I3).
  - verify: `dart test test/cloud/drive_sync_engine_test.dart` — new lazy tests (UT-PULL-1, IT-LAZY-1/2/3, UT-EVICT-1, IT-SYNC-1/2, REG-DUAL-1) green AND every pre-existing test unchanged and green.

- [x] **T2 — Mount-root containment for remote items** (I4)
  - what: lazy pull + hydrate reject a remote `DrivePath` outside the mount root (path parse already rejects `..`/controls; engine skips foreign items item-wise with `invalidResponse`, logged via `onWarning`).
  - verify: UT-PATH-1 in `test/cloud/drive_sync_engine_test.dart` (paths `../../escape.md`, NUL, alias escape never written to env).

- [x] **T3 — HydratingEnv decorator** (`lib/src/cloud/hydrating_env.dart`)
  - what: `ExecutionEnv` decorator wrapping the sandbox env. Metadata (`listDir`, `fileInfo`, `exists`, `absolutePath`) answers from inner env or placeholders (cloud size/mtime/mime, `contentLocal=false`). Content calls (`readTextFile`, `readTextLines`, `readBinaryFile`, `readRange`, `fileInfo` with content) on a placeholder hydrate first; hydration failure → `FileError(unknown, cause: DriveProviderException)` — never silent-empty (I1). Passthrough for non-mount paths and non-driveSync construction (null engine).
  - verify: `dart test test/cloud/hydrating_env_test.dart` — placeholder list metadata, read→hydrate-once, second read local, failure typed error, non-mount passthrough.

- [x] **T4 — Write capture in HydratingEnv**
  - what: every write inside the mount scope (`writeFile`, `appendFile`, `writeBinaryFile`, `createFileExclusive`, `remove`, `createDir`, `renamePath`) captures through the engine (`enqueueUpload`/`enqueueDelete`; `renamePath` → `provider.move` when `capabilities.move`, else upload+delete). Bytes above `capabilities.maxFileBytes` stay local-only with `tooLargeForDrive` (never uploaded, never deleted).
  - verify: `test/cloud/hydrating_env_test.dart` — write→pending op; append captured; rename captured; delete captured; oversize → `tooLargeForDrive`, zero upload calls (IT-CAP-1 at env level).

- [x] **T5 — AinPlatformDriveProvider** (`lib/src/cloud/ain_platform_drive_provider.dart`)
  - what: pure-Dart `DriveSyncProvider` over an injectable HTTP transport (`DriveHttpTransport` typedef; no dart:io). `list`→`GET /drive/files?prefix&limit&cursor`; `get`→`GET /drive/files/:id`; `download`→`GET /drive/files/:id/content`; `upload`→`POST /drive/files` then `PUT /drive/files/:id/content` with `base_revision` (409/412 → preconditionFailed→conflict); `delete`→`DELETE /drive/files/:id`; `changes`→`GET /drive/changes?cursor=` with fallback to full listing (`include_deleted=1`, cap 10 000 → transient 'cursor required'); `quota`→`GET /drive/quota`. `Authorization: Bearer` from an injectable token provider (memory-only). 401 → `providerReauthRequired`. JSON mapping: `revision`, `deleted_at` → tombstone, `pending` → not-yet-ready (skipped item).
  - verify: `dart test test/cloud/ain_platform_drive_provider_test.dart` — UT-MAP-1 mapping, UT-CAPS-1 capabilities/move fallback, 401/quota/409 mapping, changes fallback + cap, endpoint host pinning.

- [x] **T6 — driveSync product-profile block** (`lib/src/product/fa_product_config.dart`)
  - what: parse-or-drop `driveSync:` block `{mode: lazy|eager (default lazy), endpoint, cacheBudgetBytes (default 200 MiB), maxFileBytes (default 50 MiB)}` — HTTPS-enforced like other endpoints. `FaProductConfig.driveSyncConfig`, `driveSyncEnabled` (flag `driveSync` + config, not stock). Invariant I7: `driveEnabled` is false when `driveSync` is enabled (Drive rail suppressed).
  - verify: existing product-config tests + new cases in the product config test file (parse, drop-malformed, HTTPS reject, I7 suppression).

- [x] **T7 — Controller triggers + signed-out local-only** (`flutter_app/lib/services/cloud/drive_sync_controller.dart`)
  - what: `scheduleFlush()` — debounced 2 s flush after a captured write; pull triggers: `pull()` on `refresh()` (app start/files open), `notifyFilesVisible(bool)` (60 s timer while visible), `notifyFocus()`; `signOut()` → `localOnly('signed out')`, zero network, queued writes stay pending; `signIn(identity)` → fence advance + flush.
  - verify: `flutter_app/test/services/drive_sync_controller_lazy_test.dart` (or the repo's existing flutter test tree) — debounce, focus/visible triggers, signed-out zero-call (IT-TRIG-1, IT-AUTH-1 with fakes).

## Decisions
- Engine default mode stays `eager` — the profile layer (`driveSync.mode`, default lazy) passes lazy explicitly. This keeps every existing engine test (REG-EAGER-1) untouched.
- 401 maps to the existing `DriveProviderException(DriveErrorKind.providerReauthRequired)` — the contract has one typed reauth error; no parallel `DriveUnauthenticatedError` class is invented.
- UI per-file badges + Files open→hydrate wiring are a follow-up: hydration already flows through the `ExecutionEnv` seam (a host wrapping the session env in `HydratingEnv` gets AC2 for both Files preview and agent tools without FileBrowser changes); per-file badge UI requires golden updates owned by the next leg. `driveEnabled` I7 suppression lands in config (T6).
- Provider transport is an injected function, not `dart:io`/`dart:http` — `lib/` must stay web-compilable.

## Open questions
- Platform `changes` endpoint does not exist yet → v1 ships the listing fallback (ticket-sanctioned); cap 10 000 → typed transient error.
- `memory/` trees stay out of the mount (v1: sessions tree only, ticket default).
