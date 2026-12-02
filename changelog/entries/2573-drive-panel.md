---
type: feat
scope: drive
issue: 2573
---

- feat(drive,app): generic remote-drive seam + host drive panel (gh-2573) — a
  product profile can now declare a first-party drive backend (`drive:` block +
  `drive` feature flag) and the app mounts a Files-like panel: local-first
  uploads through a FIFO outbox with truthful per-row sync chips
  (unsynced/syncing/synced), typed server errors (conflict keeps BOTH versions
  until Keep local/Use remote resolves it, quota-exceeded, offline replay,
  re-auth), download via save dialog/browser, RU/EN copy. Stock Fa ships zero
  drive UI and zero endpoints (no flag, no panel, no goldens drift).
