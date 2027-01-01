---
type: feature
scope: cli
issue: 2892
---

- feat(cli): bound and gate the end-of-run headless compaction (gh-2507's
  `compactOnHeadlessExit`) so stateless/low-fill `fa -p` runs exit without
  the 2–3 minute summarization stall. The exit pass now skips an unnamed
  one-shot print run (nobody resumes the throwaway default session by
  name) unless explicitly forced, and clears a window-aware floor:
  `max(4096, round(window × headless.compactOnExitMinWindowRatio))`
  (default 0.20) — the gate below the floor is token-only, so a real
  review leg at 19% of a 700k window skips no matter how many small turns
  it took, while a learned provider message-cap proximity (gh-1680) still
  folds. `ratio: 0.0` restores the legacy gh-2507 byte-identical
  `> 16 messages || > 4096 tokens` behavior, and an unknown window keeps
  the flat floor with the legacy message dimension. The exit summarizer
  gets its own budget (`headless.compactOnExitTimeoutSeconds`, default 45)
  instead of inheriting the judge budget. Precedence:
  `--[no-]compact-on-exit` > `FA_COMPACT_ON_EXIT` > the
  `headless.compactOnExit` bool > default true; the new
  `headless.compactOnExitAlways` YAML key (documented in the parity
  registry) restores always-fold for scripted bare `fa -p` runs without
  editing every invocation. Skip reasons land as one dim diagnostic line
  naming the gate that held (the fill %, the ratio %, the kill switch,
  the ephemeral run) so A/B measurements read the decision off fa.log.
