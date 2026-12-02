---
type: feat
scope: drive
issue: 2573
---

- feat(drive,app): generic remote-drive seam + host drive panel (gh-2573, v4) —
  a product profile references its drive provider by JSR extension id
  (`drive: { provider: "jsr", extensionId, cacheBudgetBytes }` + `drive`
  feature flag); providers deliver through the harness's JSR bridge
  (`jsr.ext.drives.registerProvider`, shape-validated, per-connection
  credentials) — no endpoint/URL/payload contract lives in the harness. The
  app mounts a Files-like panel backed by the persistent local-first store
  (instant/offline tree, delta sync via `changes(cursor)`, paginated full
  re-list): FIFO outbox with truthful per-row sync chips
  (unsynced/syncing/synced), typed server errors (conflict keeps BOTH versions
  until Keep local/Use remote resolves it, quota-exceeded that clears, offline
  replay, grace read-only, re-auth), download via save dialog/browser with a
  budgeted content cache, RU/EN copy. Stock Fa ships zero drive UI and zero
  endpoints (no flag, no panel, no goldens drift).
