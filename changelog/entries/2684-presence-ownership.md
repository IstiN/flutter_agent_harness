---
type: fix
scope: network
---

- fix(network): a standalone CLI presence now writes ONLY its own session
  roster row — no whole-catalog fan-out, no cross-session retractions, and
  `stop()` marks only its own session offline instead of ALL ~800 catalog
  sessions. fa_network applies roster rows last-write-wins per device with
  no publisher identity, so every standalone CLI (used whenever the daemon
  is unreachable) could wipe the daemon's live rows: `offline` +
  `networks=[]` deletes the row and the daemon's no-op filter never
  re-sent it. This was the root cause of live sessions and their names
  (`network_poc`, `goal_builder`) vanishing from the phone roster
  (2026-12-07). The connector daemon remains the single catalog owner.

- fix(network): subagent sessions no longer appear in the network roster
  (owner 2026-12-07): the daemon filters `isSubagent` rows out of every
  upsert and authoritatively retracts rows published before the filter
  (offline + networks=[] deletes them server-side), so the phone's
  session/agent list shows real sessions only.
