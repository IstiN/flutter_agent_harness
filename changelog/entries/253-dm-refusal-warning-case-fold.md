---
type: fix
scope: network
issue: 253
---

- fix(network): gh-253 device DMs whose catalog target the resolver REFUSES
  are no longer silent: the shared connector host emits one `::warning`
  through its `onLog` seam with the concrete refusal reason — unknown alias
  (`no session matches '<name>'`), folded-match ambiguity
  (`matches=N`), a subagent-only row, or an unknown payload `sessionId` —
  right before the honest `queued / not listening` receipt. A target that
  RESOLVES but is simply not listening stays warning-free: the queued
  receipt already says everything.
- fix(network): gh-253 DM alias matching trims and then FOLDS CASE, so
  `Office@mymac` resolves a catalog row named `office` (and the title and
  folder-slug aliases likewise). Ambiguity is still judged after folding:
  rows whose names collapse together (`Dup` + `dup`) refuse with
  `matches=2` instead of waking a stranger. Session ids stay
  case-sensitive — opaque identifiers, not typed names.
