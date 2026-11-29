---
type: fix
scope: app
issue: 2528
---

- fix(app): Devices pane no longer reorders remote session rows on every
  roster frame (gh-2528) — rows were re-sorted by `lastActivity` on each
  presence heartbeat / reconnect merge, so sessions jumped under the finger
  and rows with a temporarily unknown activity fell to the bottom. The list
  is now ordered once (most recently active first) and stays stable; a row
  that flickers out of one frame returns to its old slot.
