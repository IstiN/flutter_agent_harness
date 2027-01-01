---
type: feat
scope: providers
issue: 2795
---

- feat(providers): CodeMie browser SSO accepts cookie AND JWT credentials
  (upstream `codemie-code` parity, gh-2795): the loopback callback takes the
  `token`/`auth`/`data` aliases and decodes `cookies` and/or `authorization`
  (case-insensitive `Bearer ` prefix stripped); a both-forms callback probes
  `/v1/user` with redirects disabled — non-2xx/redirect/HTML selects the
  JWT, a transport failure never falsely rejects the cookies.
- fix(providers): truthful expiry for cookie-only CodeMie sessions (upstream
  `bcdf67a1`) — the synthetic 24h expiry is gone; an opaque jar is attempted
  until the server rejects it, a real `exp` is still enforced.
- feat(cli): `/provider codemie sso` completes both credential variants and
  a re-login replaces the saved entry's credential form for the same origin
  (a stale cookie cannot shadow a fresh JWT and vice versa).
- fix(providers): CodeMie 302/HTML auth-expired messages are host-neutral
  (embedded hosts are no longer told the CLI is the only recovery path) and
  the redirect Location preview is sanitized to origin+path — query/state
  never ride the transcript; `parseCodeMieAuthExpired` exposes the typed
  provider/org/action outcome for embedded hosts.
- feat(app): the Flutter CodeMie sign-in flows decode JWT-only callbacks,
  save the Bearer key through the same typed credential, and no longer
  derive a fabricated expiry.
