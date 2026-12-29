---
type: fix
scope: auth
---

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
