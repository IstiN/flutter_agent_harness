# gh-2597 — plan

Ticket: saved provider entry lists/switches its endpoint's models with the credential it stores; editor quick-select must fetch with the stored credential and name its failures (codemie_personal after restart). Branch: `ai/gh-2597`.

- [x] T1 — RCA + plan + scope estimate committed.
  - verify: `ls outputs/rca.md outputs/gh-2597/scope_estimate.json .dmtools/plan-snapshot.md`
- [x] T2 (RED) — SDK failing tests in `test/providers/models_for_endpoint_test.dart`: CodeMie report reasons (401/403 → auth + SO hint; 500 → http(500); 200+N → note `models: N`; timeout; project header on the request), generic OpenAI `/models` reasons (401 → auth-flavored, 500 → http(500), empty 200, unparseable). Run: `dart test test/providers/models_for_endpoint_test.dart` → new tests FAIL.
  - verify: command above, exit non-zero listing only the new tests.
- [x] T3 (GREEN) — SDK: `_CodeMieDialect.fetchReport` named diagnostics + `project` param plumbed through `fetchModelsForEndpoint`/`fetchModelsForEndpointReport`/dialect → `fetchCodeMieModels`; `_OpenAiCompatibleDialect.fetchReport` named reasons; `fetch()` contract unchanged (empty info on any error). Run: `dart test test/providers/models_for_endpoint_test.dart` → PASS.
  - verify: same command green; `dart test test/providers/` green (no regressions).
- [x] T4 (RED) — fa_ui failing tests in `packages/fa_ui/test/provider_registry_test.dart`: `storedKeyFor` resolves the host-scoped slot, Copilot entry-scoped fallback, in-memory registry → `''`, Keychain error → `''` (E10), zero secure-store writes (E4). Run: `flutter test test/provider_registry_test.dart` (in packages/fa_ui) → FAIL.
  - verify: command fails on the new storedKeyFor tests only.
- [x] T5 (GREEN) — fa_ui `ProviderRegistry.storedKeyFor(id)` reusing `_secureKeyFor`. Run: registry test green.
  - verify: `cd packages/fa_ui && flutter test test/provider_registry_test.dart`.
- [x] T6 (RED) — app controller failing tests (`flutter_app/test/endpoint_models_stored_credential_test.dart`): AC1 resolved credential reaches the fetcher while `apiKey()` stays empty; AC2 session key wins; AC3 no-credential reason without a fetch; AC5 byte-scan of controller state for the fixture credential; E1 stale list kept with the auth note. Run: `flutter test test/endpoint_models_stored_credential_test.dart` → FAIL.
  - verify: command fails on the new tests only.
- [x] T7 (GREEN) — app `EndpointModelsController`: `storedCredential`/`entryRequiresKey`/`project` callbacks, fetch composition, `fetchProvenance`, keep-stale. Run: controller tests green + existing `endpoint_models_empty_reason_test.dart` green.
  - verify: `cd flutter_app && flutter test test/endpoint_models_stored_credential_test.dart test/endpoint_models_empty_reason_test.dart`.
- [x] T8 — settings form wiring: `storedCredential`/`entryRequiresKey` from the selection; `ModelIdAutocompleteField.provenanceNote` param + render; `settings_flows.dart` passes it; golden case for the note; update goldens.
  - verify: `cd flutter_app && flutter test test/settings_test.dart test/goldens/settings_golden_test.dart && python3 scripts/check_goldens.py` (from repo root; also `dart run scripts/gen_golden_guard.dart` if the guard map needs the new file — it maps lib files, no new lib file here).
- [ ] T9 — full gates: root `dart analyze` + `dart test` (deterministic), app `flutter analyze` + `flutter test`, `bash scripts/ci_fast_gate.sh` dry-run clean; format via `dart format` on touched files.
  - verify: analyze clean, suites green, gate clean.
- [ ] T10 — docs (`docs/agents/providers.md` CodeMie/app rows), changelog entry `changelog/entries/2597-stored-credential-model-list.md`, completion post-check, response.md; remove plan snapshot (`<KEY>: plan done`) BEFORE response.md.
  - verify: `git status` clean of stray files; outputs/response.md present.

## Decisions
- `auth`/`http(<status>)` tokens live in the diagnostic MESSAGE (stage stays the documented `models` vocabulary — no new stage constants).
- CodeMie auth hint by credential shape: JWT (`x.y.z` segments) → JWT-flow hint, else SSO hint (E5 "when known").
- `no-credential` reason is produced by the APP controller (app-side concept: resolver empty + entry requires a key) — no fetch is made; SDK stays store-agnostic.
- Provenance note is an English string composed in the controller (same channel as the SDK's `emptyReason` strings, not localized) — `emptyReason` is not localized today either.
- The unified picker/MediaSlotModelPage surfaces keep their current sync key resolution (out of the pinned editor path); they still gain named reasons from the dialect change.
- App-side entries carry no `project` field; the controller forwards `null` and the SDK seam makes AC6/UT-5 testable at the dispatch level (CLI parity already scopes at its call sites).

## Open questions
- Ticket open question 1 (chat switcher lists endpoint models) — second tier, owner-gated: NOT in this leg.
- Ticket open question 2 (entitlement filtering) — excluded by the ticket today.
