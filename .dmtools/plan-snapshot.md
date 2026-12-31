# gh-2895 plan

- [x] T1 (Bug 3 / AC5): `serializeConversation(messages, {includeThinking = false})` — thinking omitted by default everywhere (classic chunks, checkpoint prompts, branch summaries, estimates); explicit `true` preserves legacy output.
  - verify: `dart test test/compaction/compaction_test.dart` (new UT-5 group) green after fix; RED first (zero `[Assistant thinking]` assertion fails).
- [x] T2 (Bug 2a / AC1): `ThinkingFormat.zai` in `model.dart`; `_getCompat` auto-detects zai (`provider == 'zai'` || `api.z.ai` baseUrl); `OpenAICompletionsOptions.thinkingDisabled`; `_applyReasoningParam` emits `thinking: {type: disabled|enabled}` and never `reasoning_effort` on zai; openai format clamps disable to `'low'` (never `'none'`); openrouter/aiin send explicit `'none'`.
  - verify: new tests in `test/providers/openai_completions_test.dart` (capture outbound JSON via MockClient.streaming requestBody) — RED then green; `dart test test/providers/openai_completions_test.dart`.
- [x] T3 (Bug 2b / AC2): `StreamCallShape.disableThinking` field; catalog `_streamOpenAi`/`_streamAnthropic`/`_streamGoogle` thread it (anthropic skips disable when history carries thinking blocks — E1; google disable config floors gemini-2.5-pro at budget 128 — E3); copilot/dial/chatgpt-codex untouched.
  - verify: new matrix test `test/model_roles/provider_catalog_call_shape_test.dart` — RED then green; `dart test test/model_roles/ test/providers/anthropic_test.dart test/providers/google_test.dart` (existing suites stay green).
- [x] T4 (Bug 2c): wire `disableThinking: true` into `streamFunctionHideJudge` (judge), `streamFunctionSummarizer` (digest), `handOverCallAdapter` (handOver), memory extraction (`extractDurableEntries`).
  - verify: shape-capture tests in `test/compaction/structured/judge_test.dart`-style (stub StreamFunction capturing `StreamCacheRouting.callShape`) + existing `hand_over_ladder_test.dart` green.
- [x] T5 (Bug 1a / AC3): `StructuredCompactor.run(force: true)` below the trigger computes `effectiveTarget = min(trigger, keepRecentTokens + overhead)` and folds hide/checkpoint passes toward it (`passCount >= 1`, no classic fallback).
  - verify: new tests in `test/compaction/structured/engine_test.dart` — RED then green.
- [x] T6 (Bug 1b / E4): explicit nothing-foldable zero-pass outcome is relief — `_zeroPassIsRelief` accepts the engine's named exit reason (no LLM calls, no classic fall-through).
  - verify: new test in `test/agent/auto_compactor_test.dart` — RED then green.
- [x] T7 (Bug 1c / AC4): `compactOnHeadlessExit` passes `mergedHandOver: true` (mode table picks `merged` when S0 valid and no distinct smol; `standalone` on distinct smol).
  - verify: new/updated tests in `test/cli/` for exit compaction mode selection — RED then green.
- [ ] T8 (REG): full unit suite (`dart test` excluding llm/integration tags per dart_test.yaml) green on the final revision.

## Decisions
- `mergedHandOver: true` unconditionally on exit: `selectCompactionMode` already implements the full mode table (distinct smol → standalone), so no host-side branching is needed.
- Z.AI thinking: explicit `thinking: {type: enabled}` whenever `model.reasoning` (server default is on; explicit equals no behavior change), `disabled` when off requested. Non-reasoning models send nothing.
- E2 (OpenAI): disable on a reasoning model sends `'low'` regardless of the carried level (never `'none'`); a non-reasoning model sends nothing.
- E1 (Anthropic): the disable request degrades to a no-op inside the anthropic adapter when `context.messages` contain `ThinkingContent` in assistant history (keeps S0 prefix/caches valid); standalone judge/digest/memory calls have single-user-turn contexts, so they always disable.
- E3 (Google): `_getDisabledThinkingConfig` floors `gemini-2.5-pro` at `thinkingBudget: 128` (flash stays 0; gemini-3 pro/flash keep MINIMAL/LOW levels).

## Open questions
- None blocking; all wire contracts pinned by the ticket.
