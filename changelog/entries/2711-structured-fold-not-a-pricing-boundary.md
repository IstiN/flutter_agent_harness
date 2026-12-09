---
type: fix
scope: compaction
issue: 2711
---

- fix(compaction): a structured fold is no longer treated as a context
  boundary for resume calibration pricing (gh-2710). Only a classic
  compaction — or a complete walk to the file head — vouches for a
  provider report; a mid-chain tail whose newest boundary is a structured
  fold (`compact_checkpoint` / hidden range) now resumes unmeasured
  (`budget=none`) instead of pricing the report against the short slice
  after the fold, whose collapsed denominator clamped the overhead ratio
  at the x4 ceiling and drove pass-after-pass re-compaction of a healthy
  session. When a context does open, the report is priced against the
  projection the request really carried (`Session.projectPathMessages`:
  classic transform + hidden markers + checkpoint text), not the raw
  records of the span.
- fix(compaction): the same completeness rule now decides which loaded
  usage anchors survive the projection (`Session._staleUsageAnchorEntryIds`)
  — a mid-chain path whose newest fold is structured vouches for no anchor,
  so the app and embedded hosts stop deriving the overhead calibration from
  a report whose request carried the history the residency window dropped
  (the same phantom, reached through `AgentState.messages`). Such a turn is
  priced on the honest heuristic until the first live reply re-anchors it.
