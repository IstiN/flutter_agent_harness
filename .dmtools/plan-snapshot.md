# gh-2759 — plan: one post-fold basis (windowed compaction)

One sentence: a durable windowed-compaction checkpoint becomes the single
live-and-resumed context basis; no stale-basis compaction repeat.

## Root causes (from the ticket, verified against current code)

1. `StructuredCompactor._buildView` builds `RecordSeqIndex(await
   session.getEntries())` — windowed storage's `getEntries()` returns only
   the resident `_entries`, while the branch path (`getBranch`) also walks
   `_appendedBelow`. Below-window covered records get `seqOf == null` → no
   ledger entry, `summarizedCount == 0` → durable checkpoint reported
   `no-op` (CLI predicate at `agent_cli_compaction.dart`).
2. `Session._staleUsageAnchorEntryIds` (session_tree.dart) on an
   incomplete/mid-chain prefix spares every record in `_appendedSinceOpen`.
   The pre-fold fresh usage anchor survives the checkpoint append →
   `estimateContextTokens` keeps trusting it → post-fold estimate stays
   flat (493k-style) although the projection shrank.
3. `_runCheckpointPasses` gates the next pass on that flat estimate →
   spurious second summarizer while CLI pre-flight holds the input busy.

## Tasks

- [x] T1 (RED): incident-shaped regression — single-writer windowed
      fixture (tiny caps → `loadOlder` slides the newest side out → fresh
      appends land in `_appendedBelow`), fresh pre-fold usage anchor,
      `StructuredCompactor.run` with a counting fake summarizer.
      Assert: checkpoint appended; `summarizedCount == 5`; post-fold
      estimate strictly < pre-fold; exactly ONE summarizer call.
      Verify: `dart test test/compaction/windowed_post_fold_basis_test.dart`
      — new assertions FAIL before the fix.
- [x] T2 (GREEN): BranchBasisView — branch-complete `RecordSeqIndex`:
      new factory `RecordSeqIndex.branchComplete(branch, entries)` in
      `structured/projection.dart` (below-window branch records first in
      root-first order, then resident entries, deduped by id); `_buildView`
      uses it. Bounded: holds references already in memory.
      Verify: T1 count assertions go green; no dup ids (UT-02).
- [x] T3 (GREEN): AnchorBoundary — `_staleUsageAnchorEntryIds`: on an
      incomplete prefix whose newest fold boundary is fresh
      (`_appendedSinceOpen`), reset every anchor at/before the boundary
      (fresh or not) plus non-fresh after it; keep today's rules otherwise
      (complete-prefix boundary cut; fresh-spared when boundary is not
      fresh — gh-2237).
      Verify: T1 anchor/basis assertions green; gh-2237 suite stays green.
- [x] T4 (GREEN): truthful receipt — CLI no-op predicate never classifies
      a written checkpoint pass (`structured·ckpt` /
      `structured·ckpt-escalation`, ok) as no-op. Extract the predicate
      for direct UT.
      Verify: UT truth table — durable checkpoint never no-op; empty pass
      may be no-op.
- [x] T5 (UT/IT battery): anchor truth table (pre/at/post boundary ×
      fresh/loaded × complete/incomplete prefix), post-boundary anchors
      survive (UT-04), live/reopen equivalence of ids + basis (IT-04
      seed), necessary second pass allowed when post-fold basis genuinely
      over trigger (IT-03 seed).
      Verify: new tests green.
- [ ] T6 (suites): `dart analyze`; format; run
      `test/compaction test/session test/agent` plus storage/CLI suites
      touched by the change; fix regressions (AC8).

## Decisions

- Seq-index union order: below-window-on-branch records first (root-first
  branch order), then resident `_entries` in file order; dedupe by id
  keeping the first occurrence. Seq aliases are cosmetic (marker text);
  durable identity is record ids — live/reopen equivalence is asserted on
  ids + token basis, not alias numbers (AC7 wording).
- Anchor rule keyed on "newest fold boundary record is fresh this open" —
  no new session state, no storage format change; O(path) per projection
  build as today.
- CLI predicate change keyed on the existing `fallback` label of
  checkpoint passes (kind→label mapping is 1:1 in the adapter); no new
  fields on the hooks types (compat).
- No changes to `getEntries()` semantics (many callers depend on it); the
  branch-complete view lives at the compaction boundary (`_buildView`)
  per the ticket's BranchBasisView placement.

## Open questions

- None blocking. Second-writer diagnostics (REG-04/E14 tier 2) out of
  scope for this leg beyond single-writer correctness; E2E PTY fixtures
  (E2E-01..03) are covered by existing CLI suites' shape — extend only if
  the core fix leaves an observable gap.
