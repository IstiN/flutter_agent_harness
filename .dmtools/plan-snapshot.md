# gh-260 — plan

Ticket: keyless custom providers must survive roles-mode switches and the provider queue.

- [x] T1 — RED reproduction test (IT-1/UT-2): roles mode, keyed provider active, switch to a saved keyless custom entry → serving binding must become local (baseUrl+model, empty key); old provider zero calls. Also AC3 lock: keyed-missing switch in roles mode → visible error, no success record, old binding intact. Files: `test/cli/agent_cli_roles_test.dart` (+support). Verify: `dart test test/cli/agent_cli_roles_test.dart` — new tests RED.
- [x] T2 — Keyless provenance on the saved entry: `CustomProviderEntry.keyless` (parse `keyless: true` from yaml, `?keyless` in toYaml, ctor param, only-new-saves write it; legacy configs unchanged). Verify: `dart test test/cli/custom_providers_test.dart test/cli/agent_cli_provider_test.dart` green + new round-trip case.
- [x] T3 — Wizard writes the marker: `applyCustomProviderSetup`/`_recordSetupEntry` sets `keyless` when a new/edited save has no token and no keyName; keyed save clears it. Verify: `dart test test/cli/add_provider_picker_test.dart test/cli/agent_cli_provider_test.dart` green.
- [x] T4 — `switchProvider` roles branch: keyless pin for custom endpoints with no credential (entry marker wins; else custom endpoint + no typed token/keyName + nothing resolvable); empty session `apiKey`, no secret probing, no env seeding; hosted catalog defaults unchanged (loud missing key). Verify: T1 tests GREEN.
- [x] T5 — `switchModel` re-pin preserves a keyless chain head (no scoped-name re-derivation); `_switchToCustomModel` same rule for `models:` defs. Verify: new/updated cases in `test/cli/agent_cli_roles_test.dart` green.
- [x] T6 — `startAgentModelFlow` (settings) + `_repinRolesChain` (session restore): keyless saved entry → keyless persisted/live ref. Verify: `dart test test/cli/agent_cli_roles_test.dart test/cli/agent_cli_folder_model_restore_test.dart` green.
- [x] T7 — fa_ui `TaskRoleConfig.keyless` provenance + `StoreBackedRolesMap` builds a keyless `ModelRef`; legacy absent-field compatibility (E7). Verify: `flutter test` for the fa_ui store tests.
- [x] T8 — `ProviderQueueEntry.keyless` + queue runtime: an explicitly keyless entry serves instead of being skipped; implicit missing-key heads still skip loudly (E5). Verify: `dart test test/cli/providers_queue_test.dart` + new round-trip case.
- [x] T9 — Legacy smol fallback (`flutter_app/lib/services/agent_service_compaction.dart`): unresolved keyless role override must not reuse the main connection's key. Verify: flutter_app tests for the compaction service.
- [x] T10 — REG sweep: `test/cli/agent_cli_provider_test.dart`, `test/cli/model_resolver_test.dart` (test/model_roles), `test/cli/providers_queue_test.dart`, fa_ui `keyless_guard_test`, app `settings_test`/`provider_connection_guard_test`; full `dart test` for lib/. Verify: all green.

## Decisions
- Intent contract: saved-entry `keyless: true` marker wins unconditionally (E1: stale endpoint key ignored). Legacy entries without the marker keep today's interpretation (E7): a resolvable endpoint key → named pin; nothing resolvable + custom (non-default) endpoint + no typed token → keyless. Hosted catalog default endpoints are never inferred keyless (loud missing-key refusal stays).
- `ModelRef.keyless` stays the single runtime semantics; `apiKeyName` stays mutually exclusive with it.
- Media slot pickers are tier-2 (ticket) — only touched if the shared result type requires it; not planned.
- CLI non-roles paths: byte-for-behavior unchanged (regression-only per ticket).

## Open questions
- None blocking. (E4 disambiguation — two entries sharing a baseUrl with different intents — is covered by per-entry markers, not baseUrl-derived names.)
