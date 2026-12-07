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

- fix(network): presence heartbeat frames now stamp each session row's
  `networks` (daemon and standalone CLI). Before, EVERY heartbeat wrote
  `{id,state}`-only rows with networks=[] and the server's last-write-wins
  apply hid the sessions from every network on read — the second publisher
  behind the invisible live sessions was the daemon's OWN WS presence
  (fa_network trace 2026-12-07). Server-side merge (fa_network 2bbdb00)
  preserves stored fields on empty input; this client fix makes the wire
  itself honest so new sessions are visible even before the first rich
  roster PATCH.

- fix(network): roster and presence session titles are clipped to the
  server's 64-Unicode-codepoint display limit (with an ellipsis), including
  long session names and cwd-folder fallbacks; previously one overlong
  title could reject the whole session row.
- fix(cli): the connector daemon logs its selected session-catalog root and
  emits an explicit Full Disk Access warning when macOS privacy protection
  forces the App Group fallback. The launchd daemon was observed receiving
  `EPERM` on a directory listing; this is an operational access failure,
  not a roster-title serialization failure.

- fix(network): uncatalogued live sessions now publish their cwd folder as
  the roster title when no display name is available, instead of making the
  app render `CLI · <folder>`; daemon and standalone `stop()` also publish
  an offline row for those sessions so they cannot remain ghost-live.
- fix(network): standalone WS presence heartbeats now expose only the CLI's
  own session, matching REST PATCH ownership rather than overwriting every
  daemon-owned session state every heartbeat.

