---
type: feat
scope: sandbox
issue: 2524
---

- feat(sandbox): browser `curl`/`wget` basic GETs now use the authenticated
  host HTTP V1 relay with safe headers, bounded text responses, truthful
  output/status/error semantics, cancellation, and no direct-target fallback.
  Redirects are followed client-side with the live SDK cube policy checked
  before every hop, including mid-session revocation.
- fix(host): host fetch/search/shell failures now decode typed redacted 429
  envelopes and bounded Retry-After delays into actionable results without
  automatic retries or direct-provider fallthrough.
