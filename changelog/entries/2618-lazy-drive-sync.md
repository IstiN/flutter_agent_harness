---
type: feat
scope: drive
issue: 2618
---

- feat(drive): gh-2618 Files = Drive — lazy cross-device sync of the sandbox
  through DriveSyncEngine (on-demand hydration, no bulk download). New
  `DriveSyncMode.lazy` (opt-in per product profile; `eager` stays the
  byte-identical default, REG-EAGER-1): remote pull records cloud-only
  placeholders (size/mime/mtime, zero `download` calls — I2, test-counted),
  `hydrate(scope, identity, path)` fetches bytes on first read with
  single-flight dedupe (I1: a placeholder is never read as empty content —
  a failed hydration is a typed `FileError`), and `evictToBudget()` returns
  only synced, non-dirty content to placeholder state under
  `driveSync.cacheBudgetBytes` (I3). `HydratingEnv` wraps the sandbox env
  for driveSync products: placeholder metadata, hydrate-on-read, write
  capture (write/append/binary/exclusive-create/rename/delete; dirs are
  implicit in the platform namespace — documented), `/sessions` ↔ `/drive`
  path mapping. `AinPlatformDriveProvider` speaks `/platform/v1/drive/*`:
  item-wise path validation (I4), pagination cursor rides the page (no
  shared mutable cursor), error bodies redacted before they persist
  (UT-SECRET-1), 401→reauth, 409/412→precondition, changes-404→capped
  listing fallback, quota→`quotaExceeded` (never drops local bytes),
  no-token=zero network (AC8). The per-file upload cap defaults to the AIN
  platform value (4 GiB — the real gate is the quota, never a small fixed
  cap). `FaProductConfig.driveSync` block: off by default, HTTPS-gated,
  `lazy` default; products with `driveEnabled=false` suppress the legacy
  «Диск» rail (I7). `DriveSyncController` triggers: debounced flush (2 s),
  pull on Files-visible/focus/60 s cadence — every scheduled arm is quiet
  (errors land in `lastError`, never an unhandled zone error), sign-out
  fences to `localOnly` with zero network and sign-in re-fences + flushes.
  l10n: `cloudOnly`/`tooLargeForDrive` status labels (en/ru).
