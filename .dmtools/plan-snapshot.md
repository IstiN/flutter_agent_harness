# gh-2864 — Session archive (plan)

A session can be archived (reversible, cross-host JSONL flag `session_archived`)
so it disappears from every normal session list while staying on disk and
restorable from Settings → Archived sessions / CLI.

- [x] T1 — Record + tree API. `SessionArchivedRecord`
      (`type: 'session_archived'`, payload `{archived: bool}`) in
      `lib/src/session/session_record.dart` (+ `fromJson` case);
      `Session.appendArchived(bool)` (seal-class `session_archived`) and
      `Session.resolveArchived({maxPages})` (newest record wins, absent =
      false) in `session_tree.dart`.
      verify: `dart test test/session/session_archive_test.dart` — round
      trip, absent=false, newest-wins, rename independence.
- [x] T2 — Bounded probe + repo quick API. `SessionChunkReader`
      `readNewestSessionArchived()` mirroring `readNewestSessionInfo`
      (needle `"type":"session_archived"`, head+tail windows);
      `JsonlSessionRepo.sessionArchivedQuick` (+ batch) over `.part-NN`
      newest-first; listing-index entry learns `archived` with the same
      stat invalidation as names (`withArchived`, remember/known).
      verify: `dart test test/session/session_archive_test.dart`.
- [x] T3 — Repo filtering. `SessionRepo.list()` default excludes archived;
      new `SessionRepo.listArchived()` returns only archived;
      `JsonlSessionRepo` implements both (index-cached flags + bounded
      batch probe for unknowns); `cleanupEmptySessions` treats archived
      header-only files as deliberate state (never litter-deleted).
      verify: `dart test test/session/session_archive_test.dart
      test/session/session_repo_test.dart`.
- [x] T4 — Headless CLI. `fa session list --archived` (archived-only
      listing, same renderer), `fa session list --json` additive
      `archived` field, `fa session archive|unarchive <name|id>` verbs;
      `cli_args.dart` usage/help/flags.
      verify: `dart test test/cli/session_tree_test.dart
      test/cli/session_archive_cli_test.dart`.
- [x] T5 — Interactive CLI. `/archive-session [name]` (active default;
      archive-active switches to next active or mints fresh),
      `/unarchive-session <name>`, `/archived-sessions` (list);
      `/session <archived>` + boot `--session <archived>` refuse with
      restore hint (no silent duplicate creation); slash_menu +
      cli_help entries. `/sessions`, picker, `/resume` are filtered at
      the repo (T3).
      verify: `dart test test/cli/session_archive_cli_test.dart
      test/cli/sessions_picker_test.dart test/cli/session_name_resolution_test.dart`.
- [x] T6 — Flutter manager + menu. `FlutterSessionManager.archiveSession`
      (append record, close live slot without deleting file, invalidate,
      notify), `restoreSession`, `listArchivedSessions`;
      `showSessionActionsMenu` gains gated `archive` item (hosted listing
      disabled like delete); archive-active falls back exactly like
      delete-active (mint fresh). l10n keys in app_en/app_ru ARB.
      verify: `flutter test` in flutter_app (menu + manager tests).
- [x] T7 — Settings → Archived sessions. `SettingsScreen` gains optional
      `sessionManager`; new section (legacy + `_categorySections.others`)
      built from `SettingsGroup`/row primitives listing archived sessions
      (title, folder, timestamp) with Restore + empty state.
      verify: `flutter test` in flutter_app (settings archive tests).
- [ ] T8 — Full gates. `dart analyze`, `dart format`, full `dart test`,
      `flutter test` — all green on the final revision.
      verify: commands above, exit 0.

## Decisions

- Open Q1 (active-session archive): switch to next active session, mint
  fresh when none — mirrors the existing delete-active pattern.
- Open Q2 (session_search / history search): unchanged — archive is a
  list-visibility flag, not deletion; `session_search` keeps finding
  archived transcripts (proposed default, pinned).
- Open Q3 (confirmation/undo): direct menu action, reversible — no new
  dialog (proposed default, pinned).
- Open Q4 (CLI spellings): `/archive-session [name]`,
  `/unarchive-session <name>`, `/archived-sessions`,
  `fa session archive|unarchive <name|id>`,
  `fa session list --archived`; `--session <archived>` refuses with a
  restore hint (proposed default, pinned).
- Open Q5 (Settings placement): `SettingsCategory.others` section using
  existing `SettingsGroup` + row primitives (proposed default, pinned).
- Filtering lives in `JsonlSessionRepo.list()` (default excludes archived)
  so every existing consumer (CLI lists/picker/resume, app
  listPersistedSessions, CloudSessionRepo delegation) hides archived
  sessions without per-caller edits; explicit archived management uses
  `listArchived()`.
- Retention sweeper walks files directly (not `repo.list()`), so archived
  sessions are still counted/deleted by policy — no change needed (AC7).

## Open questions

- TUI `/archived-sessions` picker: line list in both modes (restore via
  `/unarchive-session <name>`) — a TUI picker wiring for restore is not
  in this leg; the CLI list + unarchive covers UC-3/AC5.
