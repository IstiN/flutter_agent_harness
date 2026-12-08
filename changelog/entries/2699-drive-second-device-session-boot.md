---
type: fix
scope: drive
issue: 2699
---

- fix(drive): a second signed-in device now sees the chats Drive already
  holds. The Files = Drive wiring pulls once right after it resolves
  (previously the first pull only ran on a Files-surface open, focus or the
  60 s timer) and publishes `DriveSyncWiring.remoteContentReady`; the
  session manager subscribes to it through `externalContentChanged` and
  drops its cached listing plus notifies listeners, so the boot listing
  that ran against the passthrough namespace («0 persisted sessions»)
  catches up without an app restart. Wired at every manager construction
  site — boot restore, the empty-manager home and the setup connect flow.
- fix(drive): the refresh covers EVERY pull, not just the boot one:
  `DriveSyncController.contentPulled` fires once per settled pull (focus
  arm, Files-visible cadence, `synchronize`) and the wiring forwards it to
  `remoteContentReady`, so a chat created on another device mid-session
  appears without a restart.
