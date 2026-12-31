---
type: feat
scope: session
---

- feat(session): sessions can be ARCHIVED — a reversible, cross-host
  `session_archived` JSONL record (append-only, newest wins, absent =
  active) that hides the session from every normal list while it stays
  on disk, restorable later (gh-2864).
- feat(repo): `SessionRepo.list()` excludes archived sessions by default;
  the new `listArchived()` is its exact complement. Flags ride bounded
  head/tail probes with a 3-layer cache (in-process stat memo, listing
  index learned flags folded into the listing's own snapshot write,
  bounded 16-way probe fan-out) so warm listings stay content-read-free
  and the gh-2321 one-write settle contract holds.
- feat(cli): `/archive-session [name]` (active default; archive-active
  switches to the next active session or mints a fresh one),
  `/unarchive-session <name>`, `/archived-sessions`;
  `fa session archive|unarchive <name|id>` and `fa session list
  --archived`; `fa session list --json` rows gain an additive `archived`
  field; `/session <archived>` and `fa --session <archived>` refuse with
  a restore hint instead of silently minting a same-named duplicate.
- feat(app): the shared 3-dot session menu gains Archive (gated on
  hosted listings like delete; archive-active falls back exactly like
  delete-active), and Settings → Others → Archived sessions lists them
  (existing card/row grammar, empty state, Restore) via the new
  `FlutterSessionManager.archiveSession` / `restoreSession` /
  `listArchivedSessions`.
- chore(retention): archived sessions are deliberate state — never
  litter-deleted by the empty-session sweeps, still counted/removed by
  the retention policy; archive never moves, copies or deletes files.
