---
type: fix
scope: providers
issue: 2597
---

- fix(providers): the provider editor's model quick-select fetches with the
  credential the saved entry already stores (gh-2597) — after a restart the
  CodeMie SSO entry (`codemie_personal` shape) sent `/llm_models` with an
  EMPTY credential and failed silently, so the entry kept the one modelId
  chosen during the SSO flow. The app controller resolves the entry's stored
  secure-store credential through a new `ProviderRegistry.storedKeyFor` (the
  same host-scoped `FA_KEY_<HOST>` slots + the entry-scoped Copilot fallback
  the boot hydration reads, strictly read-only, `''` on a locked store) and
  passes it ONLY into the fetch — the key field stays empty, a typed/session
  key still wins, and an unresolvable credential on a keyed entry names
  `no-credential` without a fetch. A stored-credential fetch shows the
  «via the stored credential · models: N» provenance note, and a named
  failure keeps a previously listed answer instead of silently blanking it.
  The CodeMie and generic OpenAI `/models` dialects name every empty answer
  (the gh-1990 provenance reaches both): 401/403 → `auth` with the
  flow-specific remediation (SSO vs JWT by the credential shape), other
  non-2xx → `http(<status>)`, timeout/transport/unparseable branch names,
  and a listed answer carries `models: N`. `fetchModelsForEndpoint(Report)`
  accept a `project` the CodeMie dialect rides as `x-codemie-project`
  (issue #1941 parity with the CLI). `ModelListDialect.fetchReport` gained
  the optional `project` parameter — out-of-tree dialects overriding only
  `fetch` are untouched.
