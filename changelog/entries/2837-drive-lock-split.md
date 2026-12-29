---
type: perf
scope: drive
issue: 2837
---

- perf(drive): split the Drive sync queue so network I/O no longer blocks
  hydration or outbox capture. `DriveSyncEngine` replaces the single
  `_operationTail` with a short store mutex held only around snapshot
  load/merge/CAS save, and a flush/pull lane that keeps their relative order
  without holding the mutex across provider calls. Saves made after network
  I/O rebase onto the latest snapshot, so concurrent enqueues and hydrations
  are kept and a lost CAS race is retried. `hydrate` runs outside the lane
  (bounded to 4 concurrent downloads, per-path single-flight kept) and never
  overwrites a local write that landed during its download. Concurrent
  `flush` calls share one in-flight flush. Pull sandbox mutations skip a path
  whose local bytes changed after the pull started (`noteLocalMutation`).
  `HydratingEnv` caches snapshot metadata for `exists`/`fileInfo`/`listDir`
  and reloads it after engine saves or a controller refresh; write, delete
  and rename capture await only the short enqueue, so the outbox stays
  durable without waiting on the network. Adds the pure-Dart
  `lib/src/runtime/runtime_protocol.dart` message and host-service RPC
  definitions shared by the planned native isolate and Web Worker runtime.
