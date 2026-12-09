---
type: fix
scope: network
issue: 2721
---

- fix(network): named long sessions kept rendering as folders in the device
  session list. Live presence now pages for the name (`resolveSessionName`)
  instead of reading only the resident tail, and the session exit mirrors the
  resolved name into the listing index after the last shutdown append.
- fix(network): a connector whose launchd process is denied the macOS App
  Group store no longer publishes `~/.fah/sessions` rows as this device's
  catalog (wrong sessions, folder labels that "jump"); it degrades to live
  sessions only. Grant Full Disk Access to the installed `fa` to restore the
  persisted catalog.
