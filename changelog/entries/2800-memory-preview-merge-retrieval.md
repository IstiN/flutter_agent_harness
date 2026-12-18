---
type: feat
scope: memory
issue: 2800
---

- feat(memory): consume `flutter_agent_memory` 0.2.6/0.3.0. `memory_add`
  now uses `rememberNote`, so an identical existing fact returns
  `created=false` + `matchedBy` with its stable id instead of a phantom
  save; new `memory_preview` dry-runs the enriched write (nothing stored);
  new `memory_merge` funnels duplicates into a kept id (tag/relation union,
  dropped ids tombstoned recoverably); `sensitive: true` is first-class on
  add/update and filterable in list/search; the flag rides the sync event
  and remote materialization. `memory_search` now uses the package's
  deterministic 0.3.0 `store.search` (BM25, RU/EN normalization, local
  alias table) instead of the LLM-backed `KBSearchEngine`, so «как меня
  зовут» reaches a stored name; every hit carries its id and match kind.
  Dependency floor: `flutter_agent_memory ^0.3.1`.
