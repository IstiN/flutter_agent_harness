---
type: feat
scope: cli
issue: 2507
---

- feat(cli): gh-2507 end-of-run headless compaction — after the background-job drain
  and before the session seal, `fa -p` runs ONE bounded compaction pass over the run's
  raw history, floor-gated (more than 16 foldable live messages OR more than 4096
  estimated transcript tokens of foldable content — everything before the newest real
  user turn, which never folds, so a lone huge prompt clears no floor; a trivial
  one-turn session stays untouched) instead of the mid-run window trigger, so a cached
  factory session resumed for the next leg starts with minimal cold-start tokens. The
  pass is forced (the `/compact` semantics) and sends no request snapshot, so the mode
  table falls to `standalone` and the digest rides the cheap/smol summarizer role; a
  structured-ladder decline falls through to the engine's own classic residual (a
  genuine zero-pass verdict stays a quiet no-op);
  `headless.compactOnExit: false` (the
  `headless:` yaml section, strict parse, non-default only persisted) is the A/B kill
  switch for the raw-cache vs compacted-resume measurement, and every skip names
  itself on the diagnostic log. What the resume depends on is preserved by
  construction (working set on the system channel, the newest real user turn — at
  exit the original assignment — exempt from the fold, checkpoint-pinned
  decisions/paths/test verdicts), and the record is honest: the pass appends its own
  checkpoint under a `compacted at exit` one-line receipt header (details behind
  `tui.showCompactionDetails`, via the new `formatCompactionReport(headerLabel:)`
  seam) and the post-hide notice is PERSISTED at the session leaf with the new
  `… records hidden at run exit …` clause (`postHideNoticeLine(atRunExit:)` — the
  `compacted: ` prefix keeps `isContextNoticeText` classifying it), so the next leg's
  first request carries the boundary. A failed exit pass never flips a finished run's
  exit code — one dim line and the next resume re-reads the raw history.
