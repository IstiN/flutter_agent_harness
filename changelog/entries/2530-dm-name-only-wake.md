---
type: fix
scope: network
issue: 2530
---

- fix(network): a DM addressed by agent name only (`office@mymac`, no
  sessionId) now resolves through the session catalog and wakes the
  sleeping session instead of sitting unacked on the relay (gh-2530).
  Delivery to a live session accepts the same catalog aliases; an alias
  matching two sessions wakes nobody rather than a stranger.
