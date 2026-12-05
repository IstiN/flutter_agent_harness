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
- fix(network): a DM fanned out on the SENDER's dm channel is now decoded
  and delivered instead of thrown as `non-local DM route left unacked`.
  The server routes fanout on the sender's channel, so on every remote
  recipient the route names a FOREIGN device — the normal inbound shape.
  Both host guards (`_decodeDmMail`, `_onDmSink`) required a local channel,
  producing a non-typed StateError that the connector classified as
  transient → unacked → the frame looped in the server backlog (live
  incident 2026-12-05, mymac `3bc31bff`, 30+ min of redeliveries). The
  local recipient and the reply route now come from `envelope.to`; local
  same-device channels keep the own-echo shape and the recipient guard.
