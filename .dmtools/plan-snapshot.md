# gh-2600 — plan (Copilot endpoints.api host routing)

Working copy. Mirror: `.dmtools/plan-snapshot.md` (committed).
Base: 88df2b4, branch `ai/gh-2600`. RCA: `outputs/rca.md`.

- [x] **T1 (RED) — exchange parses `endpoints.api` (UT)**
  - what: tests in `test/providers/copilot_test.dart` for
    `copilotEndpointsApiFromPayload` + `CopilotApiToken.endpointsApi`:
    present-valid → value (normalized, no trailing slash); absent field →
    null; `endpoints` not a map / `api` not a String → null; non-https /
    garbage URL → null; unexpected host (not `*.githubcopilot.com`) →
    null AND a warning fires on `copilotProviderCardNotice` (AC7).
  - verify: `dart test test/providers/copilot_test.dart` → new tests FAIL
    (API does not exist yet), all existing tests still pass.
- [x] **T2 (GREEN) — implement the parsing**
  - what: `copilot_oauth.dart`: add `CopilotApiToken.endpointsApi`
    (optional `fromJson` param), `copilotEndpointsApiFromPayload`
    (validate: https + `*.githubcopilot.com` host, else null; unknown
    host → warning via the card-notice channel), pass it from
    `fetchCopilotApiToken`.
  - verify: T1 tests PASS; existing copilot tests PASS.
- [x] **T3 (RED) — routing decision (UT)**
  - what: tests for the pure `routeCopilotHost` helper: business
    endpoints + enterprise entry → target business + note naming the
    correction (AC1 host); mirrored (AC2); equal hosts → no note; absent
    field → entry unchanged (AC3); custom-proxy entry host → entry kept
    + `accountHost` pinned (mismatch reported later); note/error text
    carries no token material (E7).
  - verify: `dart test test/providers/copilot_test.dart` → new tests FAIL.
- [x] **T4 (GREEN) — routing + manager plumbing**
  - what: `copilot_oauth.dart`: `CopilotHostRoute`, `routeCopilotHost`,
    `copilotAccountTypeForHost`, `isCopilotHostMismatchMessage` marker;
    `CopilotTokenManager.currentEndpointsApi` getter + once-per-token
    note gate (`shouldNoteRouting`).
  - verify: T3 tests PASS.
- [x] **T5 (RED) — streamCopilot flows (IT, FakeCopilotBackend)**
  - what: mock-client flows: AC1/AC2 chat request goes to the
    endpoints.api host with the exchanged token + the note fires once
    (not per request); AC3 no `endpoints.api` → entry host (existing URI
    snapshots stay green); AC4 custom-proxy entry + 401 → terminal error
    contains account host + remediation, does NOT contain «verify it is
    valid», exactly 1 exchange (AC5 ≤ 2), no retry; AC6 PAT mode →
    entry host kept, 401 → no exchange ever attempted; E7 byte-scan on
    note+error for the github/copilot token strings.
  - verify: `dart test test/providers/copilot_test.dart` → new tests FAIL.
- [x] **T6 (GREEN) — wrapper routing in `copilot.dart`**
  - what: per attempt read `manager.currentEndpointsApi`; target =
    endpoints.api route → proxy-ep → entry; rebuild the model with the
    final target; emit the routing note (once per token, via
    `copilotProviderCardNotice`); on 401/403 with an unrouteable pinned
    mismatch push the named terminal (no refresh retry); PAT mode
    untouched.
  - verify: T5 tests PASS; full copilot_test file green.
- [x] **T7 (RED) — CLI error line (key_status)**
  - what: test in `test/cli/key_status_test.dart`: a Copilot named-
    mismatch message renders `error:` WITHOUT «verify it is valid» and
    without the provenance suffix; a non-Copilot 401 keeps the suffix
    (REG); the dead-GitHub-token copilot exchange wording keeps
    today's attempted-provider diagnosis (REG).
  - verify: `dart test test/cli/key_status_test.dart` → new test FAILS.
- [x] **T8 (GREEN) — suppress the provenance suffix for the mismatch**
  - what: `lib/src/cli/key_status.dart` `errorLine`: when the message
    carries the host-mismatch marker, render the compact message with no
    provenance/auth suffix (the message self-contains the remediation).
  - verify: T7 tests PASS; whole key_status_test file green.
- [x] **T9 — models fetch routes by endpoints.api (E5, RED+GREEN)**
  - what: failing test in `test/providers/copilot_models_diagnostics_test.dart`
    (exchange answers `endpoints.api` = business, configured = enterprise
    → GET business/models), then apply the same priority in
    `_fetchModelsViaExchange`.
  - verify: that file green; `dart test test/providers/copilot_test.dart`
    green.
- [x] **T10 — full verification**
  - what: `dart format` on touched files, `dart analyze`, then the FULL
    `dart test` suite (background job; no regressions allowed).
  - verify: analyze clean, format clean, full suite green; REG scope
    (headers, X-Initiator, exchange spacing, key_status provenance,
    models diagnostics) all green.

## Decisions

- `endpoints.api` wins over proxy-ep and over the saved baseUrl when it
  validates to an https `*.githubcopilot.com` host (exchange = source of
  truth; I1). Absent/malformed/unknown-host → treated as absent (AC7),
  unknown host additionally warns via `copilotProviderCardNotice`.
- Custom-proxy entries (non-`githubcopilot.com` host) are NEVER
  auto-routed: the user's explicit target is respected (capability
  table); their post-exchange 401/403 becomes the named mismatch
  terminal — terminal-with-remediation, one exchange, no retry (AC5).
- Routing note rides the existing `copilotProviderCardNotice` channel
  (CLI prints `[copilot] …` + fa.log), emitted once per token lifetime
  (no cached note outlives the token, E2; per entry/credential, E3).
- Persistence of the corrected host into the entry and the
  account-type preselect in `/provider copilot` are SECOND TIER — out of
  this leg (no silent config writes; owner confirmed offer-only).
- PAT mode: no exchange exists → no `endpoints.api` → entry baseUrl;
  401 never refreshes (gh-1606, AC6).
- CLI suppression keyed on a stable message marker
  (`isCopilotHostMismatchMessage`), same pattern as
  `_attemptedProviderFrom`.

## Open questions

- Ticket open question 1 (persist corrected host automatically?): card
  says offer-only; this leg neither persists nor offers — the note only
  names the remediation. Workaround: none needed for v1.
