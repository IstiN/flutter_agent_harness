---
type: fix
scope: cli
issue: 2493
---

- fix(cli): the gh-1788 request-build coherence gate is now ENDPOINT-AWARE
  for legacy-alias models (gh-2493). A fresh env-only headless boot whose
  OpenRouter endpoint and session key come from the same declared binding
  (`OPENROUTER_API_KEY`, its documented `OPENAI_API_KEY` fallback, the
  default `--provider openai-completions` binding, `± --session`, or the
  `FA_PROVIDER_TYPE` + `FA_PROVIDER_CONFIG` shape) used to die pre-socket
  with the terminal `DIFFERENT provider family` refusal: `_legacyOpenAiSpec`
  reports `provider: openai` whenever `--base-url` is non-null (including
  OpenRouter's own default URL), `providerKeyFor` resolved the openai spec
  store-only against that endpoint (nothing, on a clean runner), and the
  foreign-family scan then found the identical key through the openrouter
  family — the legacy alias was treated as the key's endpoint identity.
  Before the foreign scan, the gate now counts the session key as ACTIVE
  when the existing endpoint key resolver resolves the same value for a
  wire-compatible catalog family whose default endpoint is
  `sameEndpoint`-equal to `model.baseUrl` (the shared one-trailing-slash
  normalization). The recognition stays endpoint-bound: catalog env names
  still cannot hijack an unrelated custom endpoint, and explicit-token,
  header-auth, keyless, saved-entry and conservative
  unknown-key behavior are unchanged (`test/cli/agent_cli_model_coherence_test.dart`,
  UT layer `test/cli/model_switch_coherence_test.dart`).
  Headless refusals now also print a surface-valid repair: `fa -p` has no
  slash surface, so the CLI adapter renders the `--provider <kind>`
  `--model`/`--base-url` flags or the `FA_PROVIDER_TYPE` +
  `FA_PROVIDER_CONFIG` JSON remedy (naming the endpoint's own key env
  var), never a `/provider`- or `/model`-shaped instruction — and the
  error line no longer truncates a coherence refusal's repair clause at
  the 300-char provider-blob clamp.
