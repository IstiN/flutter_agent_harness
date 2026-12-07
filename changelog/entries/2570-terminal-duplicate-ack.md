---
type: fix
scope: network
issue: 2570
---

- fix(network): a redelivered duplicate of an already terminally processed DM
  is now re-acked, so a relay whose first ack was lost stops redelivering
  instead of looping to its cap. In-flight duplicates still collapse without
  an ack (the original's completion decides), and a re-used `msgId` with a
  different route/ciphertext is dropped unacked as an `id_conflict`.
- The `dedup_drop` trace line now carries `state=ackable|in_flight` (or
  `reason=id_conflict`) plus `firstSeen=<ISO>`, and a terminal duplicate emits
  a replacement `ack_tx` after the drop — see `docs/dm-tracing.md`.
