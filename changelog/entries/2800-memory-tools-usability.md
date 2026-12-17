---
type: feat
scope: memory
issue: 2800
---

- feat(memory): make durable entries addressable and correctable through the
  agent tools. `memory_add/search/list` now print the stable `id=...`
  (`MemoryEntry.toolLine`); new `memory_update` calls the package's
  `updateRecord` and keeps the id, replicating a same-id upsert for project
  scope; `memory_delete` accepts exactly one of `id` or exact normalized
  `text` (package `deleteRecordByText`, tombstone per id); `memory_list`
  supports `all`, `scope` and any-of `tags`; `memory_search` supports the
  same scope/tags filters. The ordinary `sensitive` tag is the interim
  marker for private facts until flutter_agent_memory 0.2.6 adds the
  first-class flag (package reads both, no data migration). Owner feedback
  2026-12-17 — see flutter_agent_memory#6 for preview/duplicate-honesty,
  merge and retrieval phases.
