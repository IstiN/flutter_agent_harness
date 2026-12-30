---
type: feat
scope: network
issue: 2861
---

- feat(network): gh-2861 Windows connector daemon autostart — `fa network login` /
  `enroll` on Windows now registers the per-user logon launch for `fa connector run`
  (gh-2592 parity): a Startup-folder launcher script
  (`%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\dev.fa.connector.cmd`)
  written idempotently under the user profile (write-if-changed, byte-compare), no
  administrator rights, no stored credentials; the daemon is started detached
  immediately unless the state-file pid is already alive (`tasklist` probe with an
  image-name guard — cross-image pid reuse never matches). `fa network logout` stops the
  daemon (`taskkill /F` on the probed pid) and removes the launcher;
  `fa network status` renders `autostart: windows-startup dev.fa.connector.cmd`;
  the gh-2605 backfill covers pre-existing Windows enrollments through the same
  path. Failures are values (`AutoStartFailed`) — enrollment/logout always
  completes. macOS launchd / Linux systemd behavior untouched.
