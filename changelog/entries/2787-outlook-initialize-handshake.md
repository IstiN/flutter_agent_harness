---
type: fix
scope: office
issue: 2787
---

- fix(outlook): accept either official Office initialization handshake. The
  real JS adapter now races `Office.onReady()` with `Office.initialize`
  under the existing bounded attempt, preserving/restoring the previous
  initialize handler. Hosts that deliver initialize while the Promise stays
  pending can therefore reach ready and install `outlook.*` tools instead of
  timing out after 60 seconds with no mail surface.
