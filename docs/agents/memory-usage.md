# Memory usage (moved from AGENTS.md)

> Moved verbatim from `AGENTS.md` (gh-2181 — the slim-AGENTS.md card). Canonical reference; the slim AGENTS.md carries the one-line summary and points here.

## Memory is part of the system prompt

Before starting any non-trivial task, **search memory first** to pick up
durable facts the user has accumulated across sessions — preferences,
gotchas, conventions, prior decisions. Cheap to query, often the
difference between re-deriving a rule and silently violating it:

- `memory_search <topic>` for retrieval across both scopes (project =
  this repo, committed; user = global, private). 0.3.0 uses BM25 with
  RU/EN normalization and a local alias table, so «как меня зовут» reaches
  a note that says «Владимир — это моё имя»; every hit names its match
  kind (`exact`/`token`/`lemma`/`alias`/`bm25`). Read the top results
  before acting.
- `memory_search` results always carry `id=...`; keep it for corrections.
- `memory_list` to skim recent entries when the topic is fuzzy or the
  user asks "what do you know about X". Use `all: true` for
  "show everything you remember"; use `scope` and `tags` to narrow.
- `memory_preview` dry-runs exactly what `memory_add` would store,
  including enrichment, and writes nothing. Call it before a non-trivial
  save when the user should confirm; it also reports an existing match.
- `memory_add` reports `created=false` + `matchedBy` when the same fact
  already exists, instead of pretending a duplicate was saved. Use
  `memory_update` to correct in place, `memory_merge` to fold duplicates
  into one kept id (tags union, dropped ids tombstoned recoverably), and
  `memory_delete` with the id or exact stored text when the fact no
  longer holds.
- Mark addresses, contact details and similarly private facts with
  `sensitive: true` (first-class frontmatter flag; the interim
  `sensitive` tag still matches). `memory_list`/`memory_search` accept
  `sensitive: true|false`, and the marker survives restart, git mirror
  and hosted sync. This is a visibility/filter marker, not encryption;
  secret VALUES still never go into memory.
- Project-scope notes under `.fah/memory/note/` are the **local cache**
  of the hosted memory store (gh-2607): the tools write through to the
  hosted store when `memory.sync` is configured (a `url` plus the NAME
  of an env var carrying the runner token — `tokenEnv`; never the
  secret value itself, and no interactive auth on runners). The git
  file layer mirrors the same store into the committed, content-
  addressed `.fah/memory/notes/` tree, so a fresh checkout carries the
  notes with no backend at all. Backend unreachable? Writes stay in
  the cache AND queue durably under `.fah/memory/sync/queue/` (never a
  silent drop) and drain on the next connect; the boot log says
  «memory: offline».
- **Deletion is real and conflict-free** (gh-2607): `memory_delete`
  tombstones everywhere — every replica holding a stale copy converges
  to deleted, a stale add racing a delete never resurrects (Lamport
  stamp ordering), and the local cache drops the note on sync. Prefer
  `memory_update` for a correction and `memory_merge` for duplicates;
  delete when the fact no longer holds at all.
- **Secrets never go into memory.** The write path redacts
  credential-shaped values (vendor tokens, PEM blocks, connection URLs,
  high-entropy strings — gh-2607 AC6), but do not lean on it: a note
  about a secret still leaks its shape. Reference where the secret
  LIVES instead (the env var name, the config key).
- User-scope notes are global across projects — facts about the user,
  their environment, their habits. Always relevant.

Common things memory already covers for this repo: worktree placement,
shared-checkout rules, agent messaging fabric, known fragile files,
prior false-blame incidents. If the task touches one of those, search
before you start.

