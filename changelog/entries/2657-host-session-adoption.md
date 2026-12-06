---
type: fix
scope: app
issue: 2657
---

- fix(app): host-only products can finally sign into the network account —
  boot now ADOPTS the host app's persisted session when the product profile
  declares `hostConnection.sessionAdopt` (gh-2657). A branded host-only
  product (`channels: "host-only"` + `faNetwork` + `driveSync`) had no
  reachable in-app sign-in (every dialog entry is gated behind
  `networksVisible`), so Files = Drive stayed inert despite the host app
  holding a perfectly good session. When the wallet has no account, boot
  reads the two same-origin storage keys the host app publishes
  (shared_preferences JSON-quoting tolerated), requires a usable
  unexpired-JWT pair (drive-usable `sub`, fresh `exp`), seeds the wallet
  account (`provider: host`), and lets the UNCHANGED refresh cycle own it
  (`POST {authEndpoint}/api/auth/refresh`). Absent section or closed gate →
  stock behavior, byte-identical: no bridge read, no wallet write. Pinned by
  the `gh-2657` groups in `test/boot/host_session_adoption_test.dart`,
  `test/boot/app_boot_test.dart`, `test/network/network_session_manager_test.dart`
  and the adoption IT in `test/drive/drive_sync_wiring_test.dart`.
- fix(app): the Files surface no longer fails silently while drive sync
  awaits an identity — the drive area renders a truthful «Sign in to sync»
  affordance (`DriveSignInPrompt`, en+ru) instead of a blank panel. The
  action is the product's reachable sign-in path: the host `signInUrl` on
  host-only channels, the connection settings elsewhere. Golden-covered
  (`test/goldens/drive_sign_in_prompt_golden_test.dart`, guard-map entry).
