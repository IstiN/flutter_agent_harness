---
type: fix
scope: network
issue: 2736
---

- fix(web): the network OAuth popup now closes after the grant even
  though the proxy redirect leaves it cross-origin. `_completeGrant` /
  `close()` probed `popup.closed` first, and COOP makes that probe
  unreliable (Chrome: "policy would block the window.closed call"), so a
  completed flow could leave the "Sign-in complete" window on screen.
  Closing a window this page opened stays allowed — the calls are now
  unconditional with a defensive catch; `_isUsable` remains only for the
  polling path.
