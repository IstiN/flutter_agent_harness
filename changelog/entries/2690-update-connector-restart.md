---
type: fix
scope: cli
issue: 2690
---

- fix(cli): `fa connector restart` restarts an installed and active managed
  daemon via `launchctl kickstart -k` or `systemctl --user restart`.
  Manual and automatic binary updates, pub-global activation, the macOS zip
  fallback, and `install.sh` now invoke the NEW executable's restart command
  after replacing it. Stopped or unmanaged daemons stay stopped; a restart
  failure is disclosed as a warning without failing the successful update.
