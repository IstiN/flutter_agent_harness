---
type: fix
scope: cli
issue: 260
---

- fix(cli): Copilot routes by the account's real API host (gh-260) — the token
  exchange's `endpoints.api` (the host GitHub names for the credential) now
  wins over a disagreeing saved baseUrl whenever the entry points at a
  `*.githubcopilot.com` tier host, so a Business account saved as `enterprise`
  (or an org migrated after save) works without editing the config; a bold
  `[copilot]` note names the correction once per token. A custom proxy baseUrl
  is never rerouted — its post-exchange 401/403 becomes a terminal line naming
  the account host, the entry host, and the one-step fix, and the CLI no
  longer appends «verify it is valid» to it (the key is valid when the
  exchange succeeded). The `/models` fetch follows the same host routing;
  PAT mode keeps gh-1606 semantics (no exchange, no refresh on 401).
