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
