# gh-2763 — plan: `finish_reason=repeat` is a non-replayable repetition loop

Ticket: input/gh-2763/request.md. Branch: ai/gh-2763 (base 05f1c8e).

## Tasks

### [x] T1 — Finish taxonomy: `nonReplayable` class + shared replay predicate
- **what**: In `lib/src/types.dart`: add `FinishReasonClass.nonReplayable`; add
  `_nonReplayableFinishReasons = {'repeat'}` to `classifyFinishReason` (same
  trim/case normalization); add the shared positive predicate
  `finishReasonClassReplays(cls)` → true only for `transient`/`unknown`;
  add `isNonReplayableFinishFailure(AssistantMessage)` reading
  `finishReasonRetryClass`. Update enum doc for the 4-state semantics.
- **verify**: `dart test test/types_test.dart` — new table-driven cases
  (UT-1/UT-2/UT-3): `repeat` (+ case/trim variants) → nonReplayable;
  `repetition`, `repeatable`, `content_filter_repeat`, prose → outside;
  novel word → unknown; every legacy entry keeps its class;
  `decision_new(r) == decision_old(r)` for every legacy reason.

### [x] T2 — Ladder + mid-answer: predicate swap, no retry/anchor for repeat
- **what**: In `lib/src/providers/transient_retry_stream.dart`
  `_retryableWireFailure`: classified branch uses
  `finishReasonClassReplays(retryClass)` instead of `!= terminal`. This makes
  pre-commit repeat a verbatim forward (no replay, no backoff) and mid-answer
  repeat skip both `_AbortedPartial`/`_resumeAnchor` and the `_midAnswer`
  hygiene wrap (verbatim forward). Transport classes byte-identical.
- **verify**: `dart test test/providers/transient_retry_stream_test.dart
  test/providers/gh2461_finish_reason_error_replay_test.dart` + new IT-1
  (pre-content & mid-answer repeat: exactly 1 provider call, zero sleeps,
  zero notices, verbatim error preserved) and IT-2/IT-3 invariance cases.

### [x] T3 — Fallback chain: no in-place retry, no mid-answer wrap for repeat
- **what**: In `lib/src/model_roles/fallback_stream.dart`: both classified
  gates (pre-commit `_Retryable` classifier and `_midAnswerEvent`) use
  `finishReasonClassReplays(retryClass)`; repeat fails the chain over to…
  nothing — it forwards verbatim without retry/rotation.
- **verify**: `dart test test/model_roles/fallback_stream_test.dart` + new
  IT-4 cases (repeat: single call, no notice, verbatim verdict; legacy words
  unchanged).

### [x] T4 — Queue classifier: repeat is not a queue death
- **what**: In `lib/src/model_roles/providers_queue_runtime.dart`
  `classifyQueueDeath`: the finish-reason death branch fires only for
  replayable classes (`transient`/`unknown`); `nonReplayable` joins
  `terminal` in the verbatim veto (no advance, no cooldown).
- **verify**: `dart test test/model_roles/providers_queue_test.dart` + new
  paired cases.

### [x] T5 — Console/headless category: repetition-loop renderer
- **what**: In `lib/src/cli/provider_error_text.dart`: add
  `ProviderErrorCategory.repetitionLoop`; inside the
  `Provider finish_reason: ` family branch, a `nonReplayable` class renders
  the fixed line `provider stopped a repetition loop (finish_reason:
  <word>); the partial answer was not replayed` + recovery hint, key
  `repetitionLoop:<compact>`. Raw detail never enters the line.
- **verify**: `dart test test/cli/compact_provider_error_test.dart` + new
  UT-4 cases (fixed text; forbidden phrases `connection failure`,
  `the endpoint kept failing`, `Provider retry chain exhausted`, raw JSON,
  secret canary absent; legacy wrapped exhaustion text containing repeat
  still classifies as repetition via the head word).

### [x] T6 — Quarantine: failed repetition payload never re-enters model context
- **what**: (a) `lib/src/agent/agent.dart` `_createContextSnapshot`: replace
  a non-replayable failed assistant message with a content-stripped twin
  (message position preserved; serializer drops it from the wire).
  (b) `lib/src/compaction/compaction.dart` `serializeConversation`: skip
  non-replayable failed assistant messages entirely (covers compaction,
  branch summarization, structured engine prompts).
- **verify**: new IT-5 cases: request snapshot context has no failed blocks;
  serialized summarization prompt has no canary; prior history intact.

### [x] T7 — CLI recovery framing (`FailedTurnRecovery` semantics)
- **what**: `lib/src/cli/agent_cli_run.dart` `runPrompt`: capture whether the
  settled turn is a repetition failure into a new `AgentCli` field;
  `afterRun`: when set AND `postRunAutoCompactWouldFire()` (new `@internal`
  helper in `agent_cli_compaction.dart` over the existing trigger decision):
  print dim `recovering context after a failed repetition turn`, run the
  single existing post-run pass, then `context recovery complete; original
  turn failed` (pass ran) / `context recovery skipped; original turn failed`
  (no pass) / distinct failure line on cancel/throw; add one bounded
  `logDiagnostic` repetition record (provider/model/raw/attempts/elapsed/
  recovery outcome). Headless exit code already non-zero via
  `terminalStopReason` — pin with a test.
- **verify**: `dart test test/cli/` compaction/connection suites + new IT-6
  (over trigger: announce → one pass → result line, failed status retained),
  IT-7 (below trigger: no announce, no compaction call), IT-8 (compaction
  throw/cancel: primary error kept, honest recovery failure line).

### T8 — REG sweeps + full suite + docs
- **what**: Run the named REG suites (`transient_retry_stream_test`,
  `gh2461_finish_reason_error_replay_test`, `fallback_stream_test`,
  `providers_queue_test`, `agent_cli_connection_retry_test`, openai
  completions suites, post-run compaction suites) plus the full `dart test`
  gate; add changelog entry `changelog/entries/`.
- **verify**: `dart analyze` clean; `dart test` green (full suite).

## Decisions
- Predicate is a positive allowlist (`transient|unknown replay`) — matches
  the ticket invariant table verbatim; a future 5th class defaults to
  no-replay (fail-safe).
- Quarantine at TWO choke points (context snapshot + serializeConversation)
  instead of per-adapter serialization — impossible-by-construction for
  every current and future adapter/summarizer surface.
- Failed message stays in the transcript (display + session forensics);
  only model-bound projections strip it.
- Recovery framing keys off the EXISTING post-run trigger decision
  (extracted `_autoCompactTrigger`) via a side-effect-free pre-check — no
  threshold duplication, no behavior change for other error classes.
- No E2E-with-real-process tests in this leg: the E2E row requires a real
  CLI + loopback SSE harness that does not exist in-repo; UT/IT layers
  cover the same invariants deterministically. Noted in response.md.

## Open questions
- None blocking. (Ticket says none; scope note above recorded honestly.)
