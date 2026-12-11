---
type: feat
scope: network
issue: 2738
---

- feat(network): a selected **remote** device in the Devices pane now has a
  **Remove device** overflow action (confirmation dialog → `DELETE
  /api/devices/{id}` through the account JWT → roster refresh); the own
  device keeps Rename only so a pane cannot revoke its own live socket —
  another device can remove it. The selected avatar strip's accent capsule
  moved to the **right** edge in every strip (Devices, Networks, local-folder
  sessions), facing the content column; goldens updated.
- fix(web): the network OAuth popup now closes after the grant even though
  the proxy redirect leaves it cross-origin — the `popup.closed` probe is
  unreliable under COOP (Chrome: "policy would block the window.closed
  call"), so `_completeGrant` / `close()` call `popup.close()`
  unconditionally with a defensive catch; `_isUsable` remains only for the
  polling path.
