---
type: fix
scope: auth
---

- fix(auth): the web host bridge now refreshes an expired host access
  token itself (`HostSessionRefresher`: read `flutter.ainRefresh` → POST
  `{authEndpoint}/api/auth/refresh` → rotated pair written back under the
  host's own keys, one re-read retry when another tab rotated first) — the
  AIN cabinet page is not loaded while the agent shell runs, so after
  gh-2719 nothing refreshed the 24h access token and the shell hit a 401
  dead end. No refresh-token copy is kept in the harness wallet.
- fix(auth): a host-only product's ADOPTED host session whose access token
  the host bridge cannot refresh now blocks the shell with the host
  sign-in gate (falling back to the product's `signInUrl`) instead of dead
  401s with no way back — `NetworkSessionManager.adoptedSessionExpired`
  stops treating that host-only dead end as a transient blip.
- fix(balance): the rail balance reads its token through the session
  manager (`ensureFreshJwt` → the host bridge) instead of raw host
  storage, skips the request when there is no usable token, and retries
  once after a 401 with a forced credential re-read
  (`refreshAccountJwt`) — no more 401 on every 30s auto-refresh tick.
- fix(web): the branded build drops Flutter's deprecated
  `serviceWorkerSettings` registration from `flutter_bootstrap.js`. The
  generated worker is a self-unregistering kill switch whose `activate`
  navigates every window, so registering it on each load boot-looped the
  page (13 navigations in 3.6 s in the AIN HAR 2026-12-28).
- fix(voice): the voice subagent could not use deferred JSR custom tools
  (`aiin_tools`): its copied `others` loader mounted the tool into the MAIN
  agent's registry only, so the voice model got "Loaded … (now in the
  schema)" three times and gave up. The voice child now resolves deferred
  tools through the host gate into its OWN registry + schema and wires
  `missingToolResolver`.
- fix(drive): a removed widget app no longer comes back. A local delete
  flush and a remote tombstone both keep a synced snapshot row with
  `contentLocal: true` and a cleared `remoteSha256`; `HydratingEnv.listDir`
  and `_hasCloudDescendant` still synthesised the deleted app directory from
  that row, so the launcher's auto-update healer saw an empty catalog-named
  dir ("failed install") and re-installed the widget. Tombstoned rows are
  now skipped when the cloud listing is built.
- fix(voice): a voice-only chat now materialises its main session before
  the voice-call card is appended (`recordVoiceCall`). Without the session
  file the next launch allocated a fresh session id, so every per-session
  voice setting (the voice picked in the Voice Chat panel) was orphaned and
  the panel fell back to the host profile's `auto` voice.
