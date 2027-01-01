# Providers

See [cli.md](cli.md) for the `/settings` hub and CLI flags.

## Translating proxies and the `wire:` override (gh-1624)

The boot-time binding preflight validates model ⇄ dialect ⇄ endpoint
(`ProviderModelBinding.resolve`). Both dialect verdicts fire ONLY on the
three family-exclusive vendor endpoints (api.anthropic.com,
api.openai.com, generativelanguage) — the vendor-prefix verdict
(`zai/glm-5.3` naming the `zai` record) and the family verdict
(`claude-*`/`gpt-*`/`gemini-*` ids) alike; that is where a dialect
mismatch fails the boot. ROUTERS (OpenRouter, Copilot, DIAL, kimi) never
carry a verdict — they serve many families and route `vendor/` prefixes
as keys (OpenRouter's canonical ids ARE `anthropic/claude-*`), so a
`claude-*` id on an openai-completions binding over OpenRouter passes
the family check and a foreign prefix boots with a warning. On
unknown/private endpoints the `vendor/` prefix is likewise treated as a
routing key, not a dialect declaration: a mismatch boots with a
`warning: binding — …` line instead of exit 64. Translating proxies
(bifrost, LiteLLM, one-api — one host serving several dialect paths such
as `/anthropic` and `/v1`) need no extra configuration since gh-1624.
The warning is rendered wherever the binding boots: the `FA_PROVIDER_*`
notice, the provider queue (per entry, at boot and `/provider queue
test`), and the `--model`/`--base-url` flag revalidation.

`wire:` (the `FA_PROVIDER_CONFIG` key; `ProviderModelBinding.resolve`
takes it as `wire:`) declares the adapter kind the endpoint speaks,
overriding the provider record's own kind. Caveat: the override engages
ONLY when the declared wire DIFFERS from the record's own kind —
`record anthropic + wire: anthropic` changes nothing and the checks
still run. The override silences the dialect checks entirely (the caller
asserts the endpoint speaks it) and is echoed in every binding report
(`wire override:`) so a silenced check is never invisible.

## Provider catalog (CLI auth flows)

| Provider | Auth | Endpoint notes | Models list |
| --- | --- | --- | --- |
| `chatgpt` (`chatgpt-codex`) | OAuth PKCE against `auth.openai.com`; `CHATGPT_OAUTH_CREDENTIALS` blob | Responses-API SSE, `store: false`, `ChatGPT-Account-ID` header; 401 → refresh → re-persist | manual |
| `codemie` (manual) | env `CODEMIE_API_KEY` | `<org>/code-assistant-api/v1` Bearer + `x-codemie-client` (issue #2426) | `/models` |
| `codemie` (SSO) | browser SSO → cookie jar OR Bearer JWT (gh-2795, upstream parity): the callback accepts `token`/`auth`/`data` aliases carrying base64 JSON with `cookies` and/or `authorization` (optional case-insensitive `Bearer ` prefix stripped); a both-forms callback probes `/v1/user` with redirects disabled — non-2xx/redirect/HTML selects the JWT, a transport error never falsely rejects the cookies; cookie-only credentials have UNKNOWN local expiry (no synthetic 24h — upstream `bcdf67a1`), a real `exp` is enforced; a re-login replaces the saved entry's credential form for the same origin (re-login refreshes, keeps last-used model). Guided project → model pick runs on EVERY connect — a re-login leads the picker with a keep-current row; the picked project persists on the saved entry and rides requests as `x-codemie-project` (issue #1809). **Project contract (issue #1941):** the selected project must ride EVERY model request — chat, `/llm_models`, quota — and every model rebuild (boot/session restore, roles-chain failover, settings + `/model` switches) re-resolves it from the saved entry; a request WITHOUT `x-codemie-project` is billed against the user's DEFAULT project by the backend, even though the UI shows the picked one. **Client contract (issue #2426):** every CodeMie request — chat, `/llm_models`, `/v1/user`, quota — also carries `x-codemie-client` (`codeMieRequestHeaders`, value `flutter-agent-harness`): the gateway picks the BUDGET by it, and a request WITHOUT it bills the user's PERSONAL budget and 429s (`ExceededBudget`) even when the org/client budget has headroom. Per-org adaptation is config-level, never a code change: set `CODEMIE_CLIENT_ID` (CLI process env / app `.env`, folded in once at startup via `resolveCodeMieClientOverride`); at the adapter API an explicit `Model.headers`/`options` entry of the same name still wins the merge — saved custom-provider entries carry no headers map | same as manual + `x-codemie-project` + `x-codemie-client` headers | `/llm_models?include_all=true` (LiteLLM) — `_refreshModelCache` branches on `code-assistant-api` marker |
| `dial` (EPAM DIAL Core) | `Api-Key` header (adapter null key — no `Authorization: Bearer`); `?api-version=` from `DIAL_API_VERSION` env | chat at `{baseUrl}/openai/deployments/{model}/chat/completions` (deployment name in PATH via `OpenAICompletionsOptions.urlBuilder`) | `{baseUrl}/openai/models` (`fetchDialModels`, `_refreshModelCache` `provider == 'dial'` branch) |
| `anthropic` | env `ANTHROPIC_API_KEY` | `api: 'anthropic-messages'`, `https://api.anthropic.com` | context window 200k / max 16k |
| `google` | env `GOOGLE_API_KEY` | `api: 'google-generative-ai'`, `https://generativelanguage.googleapis.com/v1beta` (also Gemini media — see `MediaGateway`) | context window 1M / max 16k |
| `openrouter` | env `OPENROUTER_API_KEY` (or `OPENAI_API_KEY`); OAuth PKCE via `lib/src/providers/openrouter_oauth.dart` + `services/openrouter_oauth_*` | `api: 'openai-completions'`, `https://openrouter.ai/api/v1` | `/api/v1/models` |
| `copilot` | GitHub credential → short-lived Copilot API token exchange (`copilot_internal/v2/token`); see the Copilot section below | `api: 'openai-completions'` over the plan host (individual/business/enterprise/custom); the exchange's `endpoints.api` picks the account's API host (gh-260) — a disagreeing `*.githubcopilot.com` tier entry auto-routes (with a correction note), a custom proxy baseUrl is kept but its post-exchange 401/403 names the mismatch; the token `proxy-ep` and the saved tier host are the fallbacks | `/models` (picker-enabled, tool-call capable, `/chat/completions`-capable entries) |

## GitHub Copilot credentials

Three supported GitHub credential shapes (`lib/src/providers/copilot_oauth.dart`):

| Credential | Support |
| --- | --- |
| Device-flow OAuth token (`gho_`/`ghu_`) | **Recommended.** `/provider copilot` → GitHub device flow; exchanged for a ~30-min Copilot API token (single-flight, proactive refresh 2 min before expiry, one 401/403 refresh+retry) |
| `COPILOT_GITHUB_TOKEN` env (headless) | An OAuth token (exchanged like above) **or** a fine-grained PAT (`github_pat_…`) |
| Fine-grained PAT (pasted or env) | **PAT mode:** the exchange is skipped entirely — the raw PAT is the Bearer against the configured base URL (the seat's tier host), with the official Copilot CLI's first-party identity headers (`copilot-integration-id: copilot-developer-cli`, `user-agent: copilot/<fa-version> (<os>) term/unknown`) — the only request shape the Copilot API accepts a PAT with. No 401 refresh-retry (nothing to refresh). Requires the token's **"Copilot Requests"** permission and a Copilot seat |
| Classic PAT (`ghp_…`) | Never supported by Copilot — rejected at paste time |

Headless flows: `--provider copilot --model <id>` with `COPILOT_GITHUB_TOKEN` (OAuth or fine-grained PAT), or a saved entry's key slot (`FA_KEY_COPILOT_<NAME>`). `/provider export cicd [auth]` exports the CURRENT provider for CI/CD — the full JSON (config + embedded secret) or, with `auth`, the bare secret value for the secrets store; `/provider export` + `/provider import` move the current provider between machines via a passphrase-encrypted clipboard container (secrets never print to the transcript).

## CLI flags

CLI: `/provider chatgpt oauth [headless]` (callback server in `lib/src/cli/chatgpt_oauth_server.dart`, exported from `lib/io.dart`). `/provider codemie` asks for the org URL first (Enter applies the hosted default, issue #1809), then SSO vs JWT; `/provider codemie sso [orgUrl]` (callback server in `lib/src/cli/codemie_sso_server.dart`, exported from `lib/io.dart`) and `/provider codemie jwt [orgUrl] [token]` skip the prompt. Headless: `--provider dial --model <deployment> [--base-url …]` (dial has no default model id — `buildCliDefaultModel` throws without `--model`).

## Roles × custom providers

A `roles:` chain entry can name a saved `customProviders:` entry **by name** (issue #1552) — the natural hand-written config works instead of silently degrading to a single model:

```yaml
customProviders:
  - name: aiai
    apiType: openai          # the adapter dialect (catalog spec)
    baseUrl: https://api.bycom.by/v1
    modelId: glm-4.6
    keyName: AIAI_API_KEY    # optional: the env/secure-store slot for the key

roles:
  default:
    - provider: aiai         # names the entry above
      model: glm-4.6
```

Rules:

- **Kind-vs-name**: resolution order is catalog name, then adapter kind (`chatgpt-codex`), then the `customProviders:` registry. Registry entries can never be named after catalog providers (reserved names), so the two namespaces never shadow. An entry known to NEITHER catalog nor registry still skips + degrades exactly as before (the roles config falls back to the single model with one warning — which also prints in the TUI, not only stderr).
- **Defaults**: the entry supplies `baseUrl` and `keyName` where the chain ref omits them; explicit ref fields always win.
- **Key slots** (issue #40 precedence): a custom endpoint's key resolves
  from the entry's pinned `keyName` first, then the endpoint-scoped
  `FA_KEY_<HOST>` store slot (e.g. `FA_KEY_API_BYCOM_BY`) or its
  `_2`/`_3`… rotation stack, and only then falls back to the adapter
  dialect's catalog env names (`OPENAI_API_KEY` for an `openai` entry —
  the last-resort fallback, shared with the dialect's default endpoint).
  Export `AIAI_API_KEY=<key>` (or `/key set FA_KEY_API_BYCOM_BY <key>`)
  and every chain entry referencing the entry resolves.

## Scoped provider timeouts (issue #1554)

`connectTimeoutMs`/`streamIdleTimeoutMs` (strict positive ints, ≤ 1 h) are
valid on three config surfaces: `roles:` chain entries (map form),
`customProviders:` entries, and `models.custom:` entries. Per FIELD, the
first level that declares a value wins:

```
role chain entry > customProviders entry > models.custom entry
    > global providerTimeouts: > built-in default (connect 180 s, idle 300 s)
```

Per-field fallback: an entry overriding only `streamIdleTimeoutMs` leaves the
connect leg at the lower levels. Configs without the keys behave
byte-identically (the standing uncapped-run rule). When a scoped override is
in effect the stall line names it (`idle window 1800s (role default
override)`), so a wide window never reads as a hang.

Slow-local-model recipe: a local endpoint that thinks minutes before the
first byte needs the IDLE leg widened, not the whole config. On the role
chain entry pinning the local endpoint set only `streamIdleTimeoutMs ≈ 2×`
its worst silent prefill stretch — every cloud provider in the same config
keeps the global watchdog untouched.

```yaml
roles:
  default:
    - provider: openai
      model: local-thinker
      baseUrl: http://127.0.0.1:11434/v1
      streamIdleTimeoutMs: 1800000   # this entry only
  smol: [openrouter/openai/gpt-4o-mini]   # keeps 300s
```

Judge/smol model-class rule: the `smol` role also serves the structured
compaction hide judge — ONE call under a fixed attempt budget
(`compaction.judgeBudgetSeconds`, default 300 s) with a bounded input
(newest 512 ledger entries). Pick a class that answers within that budget
(a non-mandatory-reasoning class, or a budget sized to the class's
thinking time); a mandatory-reasoning class behind a queueing gateway can
make EVERY judge call hit the full budget. The engine defends itself: a
judge that times out falls back to the deterministic judge-less hide
after two consecutive failures, and the failure latches across runs —
auto-compact then skips the judge (deterministic hide) and pays one
probe call per window instead of the full budget per run. The named
failure line carries the attempt shape (input entries, est. tokens,
elapsed), so a slow-reasoning class reads differently from a wedged
endpoint in logs.

## Vision helpers

- `lib/src/model_roles/vision_models.dart` — shared vision heuristic (`modelIdSuggestsVision`, `visionMarker` picker checkmark, `inputModalitiesFor`): CLI model switches recompute `Model.input` from it and the model pickers show the ✓/✗ marker; `packages/fa_ui` re-exports it (one marker list for CLI and app).
- `lib/src/providers/models_for_endpoint.dart` — shared "list this endpoint's models" dispatch (`fetchModelsForEndpoint`): CodeMie `/llm_models` by URL marker, DIAL deployments by `provider: 'dial'`, else OpenAI `/models`; every model picker (CLI flows, app pages) routes through it so no dialect silently degrades to manual entry. The CodeMie and generic OpenAI dialects name every empty answer (gh-2597): 401/403 → `auth` with the flow-specific hint (SSO for cookie credentials, JWT flow for JWT-shaped ones), other non-2xx → `http(<status>)`, timeout/transport/unparseable name themselves, and a listed answer carries the `models: N` note. `fetchModelsForEndpointReport({project})` rides the saved entry's CodeMie project as `x-codemie-project` (issue #1941). The app's provider editor quick-select (`flutter_app/lib/ui/screens/endpoint_models_controller.dart`) resolves the entry's STORED secure-store credential into the fetch when the key field is empty (`ProviderRegistry.storedKeyFor` — same slots the boot hydration uses, read-only, degrades to no-credential on a locked store): the session key still wins, the field never receives the resolved value, an unresolvable credential names `no-credential` instead of fetching empty, and a successful stored-credential fetch shows the «via the stored credential · models: N» note.
