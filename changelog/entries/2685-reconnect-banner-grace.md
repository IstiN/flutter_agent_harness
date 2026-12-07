---
type: fix
scope: app
---

- fix(app): the 'Reconnecting — messages will send when back' banner no
  longer flashes on EVERY DM chat open. A fresh NetworkSession starts
  offline for the first connect (~1 s), so the ungated banner appeared on
  each open and disappeared right after (owner report 2026-12-07). The
  banner is now grace-gated: it shows only after 3 s of CONTINUOUS
  offline, and never when the link recovers inside the grace window.
  Layout and the once-visible banner are unchanged (goldens green).
