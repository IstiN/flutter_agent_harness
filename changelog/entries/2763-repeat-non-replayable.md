---
type: fix
scope: providers
issue: 2763
---

- fix(providers): `finish_reason: repeat` is a catalogued non-replayable
  repetition loop (gh-2763). A new `FinishReasonClass.nonReplayable`
  entry (exact normalized `repeat` only — speculative aliases stay
  unknown under #312) is final for the answer: the shared replay
  predicate (`finishReasonClassReplays`, positive allowlist
  `transient|unknown`) drives the transient ladder, the mid-answer
  wrapper, the model-roles fallback and the queue classifier, so a
  provider-stopped repetition loop makes exactly ONE answer attempt —
  no same-context retry, no resume anchor, no key/model rotation, no
  queue advance — and the structured verdict reaches the host verbatim.
  The failed partial is quarantined from model-bound context: the next
  answer request rides a content-stripped twin
  (`quarantineRepetitionPayload`), and summarization prompts serialize
  the turn as a fixed one-line marker so the compaction fold's hide
  bookkeeping still removes it. The console renders a repetition-loop
  category (`provider stopped a repetition loop (finish_reason:
  repeat); the partial answer was not replayed`) — never a connection
  failure, exhaustion story, raw SSE/JSON, or provider payload. Over
  the compaction trigger the post-run pass runs under an explicit
  failed-turn framing (`recovering context after a failed repetition
  turn` → `context recovery complete; original turn failed`); below it
  the turn simply ends failed. The turn status stays error throughout,
  headless exits non-zero even when recovery succeeds, and no synthetic
  `continue` or original-prompt resubmission ever fires.
