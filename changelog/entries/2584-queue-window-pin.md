---
type: fix
scope: cli
---

- fix(cli): a `FA_PROVIDERS_QUEUE` entry's explicit `contextWindow`/`maxTokens`
  now pins the model's limits against the boot-time endpoint detection —
  gh-2584. `_rolesPinnedLimits` consulted only the `roles:` chain, so a
  queue-built model carried the entry's 700000 window for microseconds
  before the `/models` refresh replaced it with the endpoint's report
  (the whole 700k leg then compacted against `/200000`, run 46900485274).
  The detection guard now consults the active queue entry too
  (`ProviderQueueRuntime.entryForModelId` — sticky-cursor entry first,
  then the first entry naming the id): a DIFFERING endpoint report logs a
  divergence note (`model context window: 700000 (queue entry pin —
  endpoint reported 200000; pin stands)`) and the pin stands; an EQUAL
  report publishes as verification into `ContextWindowRegistry` exactly
  like the roles-lane confirming-report path (gh-1742 invariant 2);
  entries without explicit limits keep today's detection semantics.
  The pin publishes at queue wiring (and re-publishes on every failover
  notice for the new entry) so children spawned after boot ride the
  pinned window (AC5). `ContextWindowRegistry.publish` docstring spells
  out the exception: a pin is never displaced by a report.
