---
type: feat
scope: network
issue: 2735
---

- feat(network): owner-requested Devices actions — a remote account device
  now has a **Remove device** overflow action (confirmation dialog, then
  `DELETE /api/devices/{id}` through the account JWT, roster refresh); the
  own device keeps Rename only, so a pane cannot revoke itself mid-socket.
  The selected avatar strip's accent capsule moved to the **right** edge in
  every strip (Devices, Networks, local-folder sessions) — the marker now
  faces the content column instead of the screen edge; goldens updated.
