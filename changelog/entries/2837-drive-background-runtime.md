---
type: perf
scope: drive
issue: 2837
---

- perf(drive): run Drive sync in a background Dart runtime so hashing,
  snapshot serialization and flush/pull/hydrate stay off the UI thread.
  Native platforms (Android, iOS, Windows, macOS, Linux) use an
  `Isolate.spawn` worker and a durable file-backed CAS store; web uses a
  `dart compile js -O2` worker that owns the IndexedDB Drive store and
  reaches sandbox files and the Drive provider through host RPC. If the
  worker cannot start, the inline engine is kept. `/project` and the
  `.fah-drive` store stay out of the synced tree, and the mobile in-memory
  fallback stays inline.
