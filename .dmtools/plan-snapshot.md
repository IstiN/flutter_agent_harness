# gh-2796 — Chrome extension CodeMie sign-in: real chat, visible model, new sessions

Four coupled root causes from the incident (panel + relay + SW). Dev-leg scope:
UT/IT-testable state-machine fixes in this repo. E2E (real Chrome/CodeMie) and
goldens noted in concerns at close-out.

## T1 — Latch refusal is a rejected outcome (AC2, UT-2)
- [x] what: `AgentService.reconfigure` + `RelayAgentService.reconfigure` throw
  `ProviderConnectionException` on add-flow latch refusal (log keeps the reason,
  adds depth for AC9). The restore-shaped internal caller
  `_restoreSessionModel` skips silently when the latch refuses (session-open
  must never hard-fail mid-flow).
- [ ] verify: relay test — latch held ⇒ `reconfigure` throws and NO
  `settings_put` envelope leaves the panel; base test — throw, model unchanged;
  `apply done` line cannot follow a refusal (throw precedes it in `_apply`).
  `cd flutter_app && flutter test test/relay_agent_service_test.dart`.

## T2 — Latches always close, every exit path (AC3, UT-1, AC9)
- [x] what: latch begin/end/refusal logs carry the depth; UT-1 tests over
  `runAiinConnectFlow` exits (success, popup blocked, user cancel, callback
  timeout via short injectable `aiinWebTimeout`, model-fetch failure, repeated
  joined attempts) assert `providerAddFlowDepth == 0` and a cleared
  single-flight; fix any leak the tests expose.
- [ ] verify: `cd flutter_app && flutter test test/aiin_mobile_connect_test.dart
  test/aiin_connect_flow_steps_test.dart test/aiin_connect_fallback_test.dart`.

## T3 — Real-provider boundary for user turns (AC4, IT-4, E8)
- [x] what: `AgentHost._runTurn` refuses the turn when the effective model is
  the AUTO `fake:not-configured` fallback (no configured provider) — sink gets
  a structured "Connect a provider" error, no `fake:` text is emitted.
  Explicit `fake:*` configured providers (E8/REG-3) and `selfTest()` unchanged.
- [ ] verify: new `browser_ext/dart/test/agent_host_provider_gate_test.dart`
  boots `AgentHost` VM-side (no chrome → memory storage): no-provider turn ⇒
  error event, no fake text; explicit `fake:test` provider ⇒ scripted reply.

## T4 — Session protocol: pencil = session_new (AC5/AC6, IT-5, E6, AC8)
- [x] what: (a) relay `newSessionAction` always non-null — busy throws a
  structured `RelaySessionBusyError`; `openSessionAction` same-id ⇒ visible
  no-op. (b) shell `newSession()`/`mintSessionFromBrand()` dispatch relay-first
  WITHOUT requiring `configForClone` (config is only the local-clone input);
  `resetViaRelay` catches the busy error ⇒ visible snack. (c) SW
  `AgentHost.openSession(sameId)` ⇒ visible no-op; `newSession` single-flight
  guard ⇒ concurrent double-dispatch cannot mint two sessions.
- [ ] verify: relay tests (busy throw, idle dispatch, same-id no-op) in
  `test/relay_agent_service_test.dart`; SW tests in
  `browser_ext/dart/test/agent_host_session_gate_test.dart`; existing
  widget/golden suites stay green (logic-only shell change).

## Full suite (final revision)
- [ ] `cd flutter_app && flutter test` and `cd browser_ext/dart && dart test`
  (and the SDK `dart test` if the touched lib/ surface requires it) — green or
  only pre-existing failures reported.

## Decisions
- Latch refusal = `ProviderConnectionException` — the established rejected
  shape (`quick_model_chip` already catches it; the fa_ui default-chat picker
  catches + snacks). No new result enum.
- Overlapping connect-flow families (CodeMie/Copilot/ChatGPT flows do not
  take the latch) out of scope — incident evidence is single-flow (AIN);
  their refusal surfaces through the gesture boundary.
- The SW gate keys on the auto `fake:not-configured` selection only.
- Same-id `session_open` recovery is covered by the hello re-broadcast;
  the explicit re-open is refused visibly on both ends.

## Open questions
- None blocking (ticket: "None required to start").
