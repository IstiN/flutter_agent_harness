---
type: feat
scope: memory
issue: 2607
---

- feat(memory): agent-shared memory that survives ephemeral runners (gh-2607) —
  project memory now syncs to the hosted store (memory.sync: url + tokenEnv,
  the identity the legs already carry; no new secrets): adds/deletes
  replicate through Lamport-stamped per-op event objects (one
  whole-object write per op — no shared-file read-modify-write, so
  concurrent runners can never lose an event), every replica gets a
  machine-unique default runner id (stem + per-process nonce; pin a
  stable one via the FAH_RUNNER_ID env var or memory.sync.runnerId —
  the fallback fires a visible degrade note), offline writes queue
  durably under .fah/memory/sync/queue and drain on connect (never a
  silent drop, a boot note says «memory: offline»), and two runners see
  each other's notes with exactly-once effect.
- feat(memory): the git file layer (gh-2607 revision v1.1, AC8/AC10-12) —
  `.fah/memory/` joins the git whitelist as a content-addressed mirror
  tree (notes/answers/questions/<id>_<fingerprint8>.md, tombstones
  under deleted/; an edit is a rename, the convergence sweep keeps
  exactly one live file per id): boot import feeds a fresh checkout
  into the store (tombstones win — a deleted note never resurrects) and
  a mirror pass after every project mutation + sync round re-projects
  the winners, so a runner leg sees prior legs' memory with NO hosted
  backend; the store's write-through cache, ledger/clock derivatives,
  offline queue and revisit reports stay local via the store's own
  .fah/memory/.gitignore plus the re-ignored root rules.
- feat(memory): deletion that actually deletes — tombstone events with
  total-order stamps (delete beats an add at an equal-or-older counter;
  ids are never reused, so a newer same-id add is a new note) converge
  every replica to deleted, and a stale add racing a delete never
  resurrects.
- feat(memory): the full revisit pass (inside /memory maintain) —
  duplicates (same content fingerprint) and explicitly self-timed
  notes ("for now", "temporary workaround", "superseded by") are named
  in a removal report under .fah/memory/revisit/; tombstoning them is
  the explicit /memory maintain --reap opt-in (a scheduled maintain
  only reports, it never silently deletes across replicas); the write
  path redacts credential-shaped values (new: sk-proj-/sk-svcacct-/
  sk-admin- vendor token shapes) and AGENTS.md carries the
  never-store-secrets policy.
