gh-2803: compaction receipts keep ONE measurement basis per run

The structured compaction engine armed on the usage-anchored basis, then
re-measured after each pass on the calibration-scaled unanchored basis —
every fold append is a projection boundary whose stale-anchor curation
resets the anchors (gh-2237/gh-2759). On session 01a288d1 a 2-record
deterministic fallback hide rendered `375654 → 256632 ok=true` while the
real request only shrank ~2k tokens: the fictional settled basis
suppressed the gh-2044 fragile-band escalation and the classic fallback,
and the session re-crossed the trigger every turn, forever.

The engine now carries ONE basis per run (`_runTokens`): armed from the
live estimate, read by every gate, margin, verdict and receipt. The
post-append re-read (`_refreshAndRebase`) re-measures on it:

- minority removal with a surviving raw tail past `reserveTokens`: the
  provider-earned basis carries forward, scaled by the raw fraction the
  transcript kept (`carried = before × rawAfter / rawBefore` — the raw
  heuristic delta prices the removed records at chars/4 scale, the
  scaling keeps the carry in the provider-earned family); the resident
  transcript is re-anchored at the carried value so the post-hide
  notice, the ctx meter and the next arming gate read the honest
  number; `basisReadTokens` reports the signed basis switch (negative
  = anchor-loss drop, positive = growth, gh-2097); the report renders
  `freed · % · basis re-read: ±N`.
- majority removal or a survivor under the reserve (gh-2759's
  whole-world/deep folds): the designed reset stands — the unanchored
  re-derivation of the new projection is the basis, receipts legacy.

A ladder that ends still over the trigger exits `false` with a named
exhaustion reason (basis, trigger, largest remaining record) instead of
an unexplained failure. Unanchored runs measure byte-identically to the
pre-fix engine.
