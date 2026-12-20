---
type: fix
scope: compaction
issue: 2803
---

- fix(compaction): receipts keep ONE measurement basis per run — a fold
  append that resets the usage anchors no longer re-prices the survivor
  unanchored × calibration (the `375654 → 256632 ok=true` fiction that
  looped compaction forever); the provider-earned basis carries forward
  and `basisReadTokens` reports the signed basis switch, and a ladder
  ending still over the trigger exits with a named exhaustion reason.
