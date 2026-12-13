---
type: fix
scope: network
issue: 2752
---

- fix(network): deleting a grouped machine from Devices no longer sends
  the synthetic `machine:<host>` id to `DELETE /api/devices/{id}` (the
  owner's 404); every real member enrollment is revoked instead.
- fix(network): aggregate agent chats use the server's friendly session
  title and device label, with a short UUID fallback instead of full
  hashes; reconnects reset the roster no-op baseline so session titles
  are republished after a server deploy.
