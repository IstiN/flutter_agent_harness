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
