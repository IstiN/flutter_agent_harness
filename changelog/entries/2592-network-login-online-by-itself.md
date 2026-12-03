---
type: fix
scope: network
---

- fix(network): a PATH-launched `fa` could never start the connector daemon —
  `wakeExecutable` used `Platform.script`, which in a compiled binary is
  argv[0]-based (`<cwd>/fa`, nonexistent), so the spawn died with "No such
  file" and the error was swallowed: after `fa network login` the machine was
  off the network until someone ran `fa connector run` by hand (mailbox wakes
  were hit the same way). Now `Platform.resolvedExecutable` + a `fa`-on-PATH
  fallback; `fa network login/enroll` also install a per-user launchd agent /
  systemd unit that keeps the daemon alive across reboots (`logout` removes
  it) (gh-2592).
- fix(network): a device-identity conflict is diagnosed in plain words —
  4+ consecutive `4001 duplicate-device-connection` closes within a minute
  mean another machine holds this device id's socket (a cloned
  `device.json`); the daemon backs off 5 → 60 s instead of dialing every
  5 s, and `fa connector status` / `fa network status` print the remediation
  (`fa network logout && fa network login` on the machine that must not keep
  the identity) (gh-2592).
- fix(network): `fa network devices --forget <id-prefix>` deletes a stale
  device enrollment (`DELETE /api/devices/{id}`, never the current device);
  the listing marks `(this device)` and warns about same-name duplicates
  (gh-2592).
- fix(network): roster PATCH no-op filter + stable snapshot fingerprint —
  `lastActivity` drift and row order no longer re-patch an unchanged roster
  every 2 s (the 429 wall on a shared NAT IP) (gh-2592).
- fix(network): presence frames carry session metadata for the newest
  sessions only, within a 16 KiB budget (the 2026-12-01 socket storm was this
  frame growing past the relay read limit) (gh-2571).
