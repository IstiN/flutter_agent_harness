---
type: perf
scope: chat
issue: 2697
---

- perf(chat): production local, relay and network-channel services now publish
  incremental `FaChatDeltaSource` events with stable row ids and explicit
  reset/batch boundaries. Assistant and thinking tail updates inspect one row
  and copy no snapshot list; relay transcript reads no longer copy the full
  message list. Includes real 100-history/100-token mobile coverage.
- fix(chat): jump-to-message follows the stable row ids the delta publisher
  binds. A positional `msg-<index>` target resolves to the live row key before
  the key pass (the index-fraction pass is the mount fallback, not the landing),
  and a loaded row id is no longer mistaken for a record id — the byte-offset
  record seek silently dropped it.
