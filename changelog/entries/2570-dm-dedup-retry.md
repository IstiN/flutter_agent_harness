---
type: fix
scope: network
---

- fix(network): a DM whose processing failed TRANSIENTLY (secure-store read
  error, mailbox write error) is no longer swallowed by the dedup window:
  the mux remembers only terminal outcomes, so the server's redelivery is
  processed again instead of being dropped as a duplicate without an ack.
  Live incident 2026-12-05: a mymac DM (`3bc31bff`) failed to decode at
  09:57, was `dedup_drop`ped at 10:01 and 10:06, and looped in the server
  backlog forever (gh-2570). Transient decode failures now also log the
  error's runtime TYPE (never its value — host errors may carry secrets)
  so the next field diagnosis names the failing component.
