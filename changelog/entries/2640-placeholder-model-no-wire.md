---
type: fix
scope: app
issue: 2640
---

- fix(app): a run on the placeholder boot connection never reaches the wire
  (gh-2640). The web/office shells boot the post-onboarding home on
  `openai-completions/placeholder` (empty endpoint, empty key); the first
  turn before a provider sign-in used to ship a real HTTP request at that
  doomed endpoint and surface the provider's `405` HTML page as assistant
  error text. The connection shape is now the registry's NON-RUNNABLE
  marker (`isPlaceholderConnection` / `placeholderModelId`):
  `providerConnectionProblem` refuses it everywhere a connection is
  applied or restored (reconfigure, boot restore, relay, provider
  linkage), the send guard refuses the turn with a localized
  "no provider connected — sign in / pick a model" message (new
  `chatNoProviderConnected` arb key, en+ru, resolved context-free via
  `processL10n()`), and `completeOnce` (the JS-app/subagent LLM handler)
  fails fast the same way — no request is built on any path.
  Non-JSON provider error bodies are summarized, never dumped raw
  (AC2): `formatProviderError` renders HTML/other non-JSON non-200 bodies
  as `"<status>: <endpoint> answered with a <HTML|non-JSON> response
  instead of a provider error"` — JSON bodies keep the classic bounded
  status+body diagnosis. Pinned by
  `flutter_app/test/pre_sign_in_placeholder_turn_test.dart` (AC4:
  zero provider calls on sendText en/ru, sendImage, completeOnce; the
  signed-in shape still runs), the AC3 cases in
  `flutter_app/test/provider_connection_guard_test.dart` (predicate,
  reconfigure refusal, boot-restore refusal) and the AC2 cases in
  `test/providers/provider_common_test.dart`.
