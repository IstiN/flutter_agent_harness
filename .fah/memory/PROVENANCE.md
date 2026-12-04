# Provenance — restored project memory (PR #2619, gh-2607 AC9)

This corpus (955 live notes and 6 tombstones under `.fah/memory/`) was
restored by `MemoryHistoryRecovery` + `MemoryFileMirror.projectTo` from the
pre-gh-2185 project memory. This record reconciles the recovery's evidence
claims against the pushed refs so "zero silent losses" stays auditable from
origin alone. It is documentation pinned by
`test/memory/provenance_record_test.dart` — update both together.

## Counts

- 955 live notes (`notes/<id>_<fp8>.md`, one per id) and 6 tombstones
  (`deleted/`) = 961 files; no id collisions between the two.
- Split: **929 ids traced to pushed refs** and **26 ids from local-only
  operator history**; the remaining 1 unreadable source path was skipped by
  the recovery and is accounted below.

## Reconciliation

`git log --all --reverse --date-order --name-status -- memory/note
memory/question memory/answer memory/deleted` over the pushed refs yields
941 unique `memory/` paths = 935 live paths (all `memory/note/`; no
`question`/`answer` records ever existed) + 6 `memory/deleted/` paths, i.e.
935 distinct live ids.

- 929 of them are in this corpus; the other 6 live ids are exactly the 6
  tombstoned notes (deletion wins — history tombstones applied to the
  store).
- Every one of the 935 pushed live paths reads clean at its last content
  commit (per-path blob read; no empty/missing blobs) — pushed history
  contains no unreadable source.
- The recovery (operator-local run, 314 commits scanned) saw 962 live
  paths = 935 pushed + 26 local-only + **1 unreadable**. The unreadable
  path existed only in operator-local WIP history that was never pushed,
  so its name is not derivable from any pushed ref; the loss is bounded at
  exactly that 1 path and no pushed path was dropped.

### Local-only notes

26 ids restored from the operator-local store/WIP history (never pushed;
dated 2026-09-16 → 2026-10-24, pre-gh-2185):
n_0972_4a03, n_0973_7ab8, n_0974_87c4, n_0974_c55a, n_0975_1da2,
n_0975_4b78, n_0976_22dd, n_0977_37aa, n_0978_4942, n_0979_9363,
n_0980_b7f7, n_0981_0d29, n_0982_eb81, n_0983_3553, n_0984_32a7,
n_0985_626e, n_0986_437f, n_0987_db29, n_0988_b910, n_0989_dd8d,
n_0990_be13, n_0991_19c5, n_1003_b156, n_1003_d081, n_1009_aa11,
n_1010_a55a.

### Tombstones

6 ids, present in pushed `memory/deleted/` history and re-tombstoned here:
n_0493_2cd3, n_0662_767e, n_0746_332c, n_0753_a4dc, n_0760_b3e5,
n_0768_89ea.

## Method

Per-path last content commits: `git log --all --reverse --date-order
--name-status -- memory/note memory/question memory/answer memory/deleted`,
then `git show <lastContentCommit>:<path>` per path (reproduces
`MemoryHistoryRecovery._walkHistory`). Corpus counts recomputed from the
checkout: unique ids in `notes/` (fp8 suffix stripped per
`MemoryFileMirror.idFromEntityFileName`) and `deleted/`.

## Forward note

The AC5 revisit sweep (stale-note review, next leg) owns a privacy pass over
this corpus: operator PII/credential pointers in note bodies must be
redacted store-side (hand-edits to mirror files are stale-fingerprint-swept
by the next projection) and the 4 notes with non-strict-YAML title quoting
normalized in the same pass.
