---
type: fix
scope: compaction
issue: 2759
---

- fix(compaction): one post-fold basis (gh-2759) — a durable windowed
  checkpoint is now the single live-and-resumed context basis. The
  structured engine builds its `RecordSeqIndex` branch-complete
  (`RecordSeqIndex.branchComplete`: below-window `_appendedBelow`
  records join the resident window in stable order), so covered records
  the resident window does not hold resolve aliases, ledger entries and
  receipt counts — a standalone checkpoint that really summarized N
  records can no longer report `summarizedCount == 0` and log as
  `no-op`. The session projection uses the same branch-complete basis,
  so live markers (`covers:` ranges, hidden indexes) render what a
  resume renders. The anchor curation gains the fresh-boundary rule: on
  a mid-chain path, a fold appended this open resets every usage anchor
  at or before its newest boundary — per-open freshness no longer
  vouches a pre-fold anchor against the post-fold projection — while
  genuine post-boundary anchors keep the gh-2237 exemption. The CLI
  no-op predicate never classifies a written checkpoint pass
  (`structured·ckpt`, `structured·ckpt-escalation`, `structured·hand-over`)
  as a no-op even when the estimate stayed flat. Together: the stale
  pre-fold basis can no longer gate a spurious second summarizer while
  the prompt pre-flight holds input busy.
