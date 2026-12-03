---
type: feat
scope: memory
issue: 2607
---

- feat(memory): agent-shared memory that survives ephemeral runners (gh-2607) —
  project memory now syncs to the hosted store (memory.sync: url + tokenEnv,
  the identity the legs already carry; no new secrets): adds/deletes
  replicate through a Lamport-stamped event log, offline writes queue
  durably under .fah/memory/sync/queue and drain on connect (never a
  silent drop, a boot note says «memory: offline»), and two runners see
  each other's notes with exactly-once effect.
- feat(memory): deletion that actually deletes — tombstone events with
  total-order stamps (delete beats an add at an equal-or-older counter;
  ids are never reused, so a newer same-id add is a new note) converge
  every replica to deleted, and a stale add racing a delete never
  resurrects.
- feat(memory): the full revisit pass (reap inside /memory maintain) —
  duplicates (same content fingerprint) and time-bounded "solved problem"
  notes are deleted and a removal report lands under
  .fah/memory/revisit/; the write path redacts credential-shaped values
  (new: sk-proj-/sk-svcacct-/sk-admin- vendor token shapes) and AGENTS.md
  carries the never-store-secrets policy.
