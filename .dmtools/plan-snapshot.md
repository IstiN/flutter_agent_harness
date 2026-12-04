# gh-2626 — memory revisit plan (955 restored notes)

Goal: read every live note in `.fah/memory/notes/`, verify actuality against
the CURRENT repo, delete stale via the real tombstone flow
(`agent_memory memory delete`, flutter_agent_memory 0.2.5), keep the rest,
report every deletion with a reason, commit the projection delta.

## Tasks

- [ ] T1: Enumerate the corpus. Dump id/title/date/tags/topics for all 955
      notes into a working TSV (`outputs/gh-2626/corpus.tsv`) + full-text
      dump for reading batches.
  verify: `wc -l` = 955; `agent_memory memory list -o .fah/memory --limit 3`
  works.
- [ ] T2: Deterministic pre-pass — run the package's own `MemoryRevisit`
      engine (0.2.5) over the corpus from a throwaway package dir OUTSIDE
      the repo: duplicate candidates (same normalized fingerprint) +
      self-timed facts (`temporary workaround|for now|superseded by`).
      Cross-check duplicates by hand before deleting.
  verify: report file lists dup groups; spot-check 3 groups manually.
- [ ] T3: Read EVERY note (batches of ~40, working ledger
      `outputs/gh-2626/revisit-ledger.md`), judge actuality:
      KEEP (durable behavioral fact / routing rule / owner directive /
      incident post-mortem with valid lesson) vs DELETE (stale claim:
      machinery changed, problem visibly solved on main, dead paths,
      exact duplicate) vs AMBIGUOUS (keep + question for owner).
      Verify claims with targeted greps/existence checks against main.
  verify: ledger covers all 955 ids with a decision each.
- [ ] T4: Delete the stale set via `agent_memory memory delete -o
      .fah/memory --id <file-base-name> --no-graph` (tombstone flow),
      then `agent_memory memory gc -o .fah/memory` to converge the
      projection (removes tombstone-content files from notes/, never
      touches deleted/). Batch-verify the on-disk delta.
  verify: first delete → notes/<id>.md gone + deleted/<id>_<fp>.md added;
  final: live count = 955 - deleted; deleted/ = 6 + deleted count.
- [ ] T5: Secrets byte-scan on everything re-surfaced (tombstone texts
      carry the original note text): scan new deleted/*.md for
      credential-shaped strings (as PR #2619 review did).
  verify: grep patterns (key/token/secret/password/PRIVATE KEY) → 0 hits.
- [ ] T6: Update the pinned provenance pair together:
      `.fah/memory/PROVENANCE.md` (new counts, local-only list minus
      deleted, tombstone section + new tombstones, revisit-pass section
      with deleted ids + reasons) and
      `test/memory/provenance_record_test.dart` (count pins + id regex
      widened to 4–8 hex for the new tombstone id shape).
  verify: `dart test test/memory/provenance_record_test.dart` green.
- [ ] T7: Run the memory-related test surface + static gate surface that
      touches the corpus; confirm no other test pins corpus counts.
      grep test/ for 955/935/961 pins.
  verify: `grep -rn "955\|961" test/ | grep -v provenance` → check hits.
- [ ] T8: Commit the data-only delta (notes/ removals + deleted/ additions
      + PROVENANCE.md + pin test), run the completion guard, write
      outputs/gh-2626/response.md: report — deleted ids + one-line reason
      each, kept count, ambiguous-kept with questions.
  verify: `git fetch origin && git log "origin/main..HEAD" --oneline`
  non-empty; delta limited to .fah/memory/** + test/memory/provenance_*.

## Decisions

- Delete ONLY via the 0.2.5 CLI tombstone flow (`memory delete`, then
  `memory gc` for projection convergence). Never `rm`, never the fa
  harness memory tools (their singular-cache mirror pass would sweep the
  whole plural corpus in this checkout — red-lined).
- Project pin bump: NOT included (leg = data-only; global CLI activation
  satisfies "update to 0.2.5 — whichever the leg uses").
- PROVENANCE.md + its pin test are updated together (the pin's own rule)
  so CI stays green after the corpus shrinks; the record gains a revisit
  section preserving zero-silent-changes auditability.
- When in doubt → KEEP + list in the report as ambiguous with a question.

## Open questions

- Tombstone file naming for new deletes yields `<id>_<fp8>_<fp8>.md`
  (id already carries the 8-hex fp) — the provenance test's id regex
  only accepts 4-hex suffixes; widening the regex is part of T6.
