---
type: fix
scope: cli
issue: 2889
---

- fix(cli): the double-Ctrl+C interactive exit (`exitInteractive130`)
  releases OUR session ownership lease inside its bounded teardown phase
  before `exit(130)` — exactly like the `/exit`/EOF teardown and the
  headless exit. A leaked `_owner.json` reads LIVE for `staleAfter`
  (~15 s), so an immediate reopen of the same session landed as a
  VIEWER of a dead owner (banner `lease: the driving fa CLI (pid N)
  looks dead — reopen this session to drive it`) and every typed line
  went into the dead owner's mailbox — the field "the process hangs"
  report (gh-2889).
- fix(cli): a boot that becomes a viewer appends ZERO session bytes
  (gh-2764 AC3) — the restore model-binding `model_change` record is
  now deferred past the lease claim (`pendingRestoreModelChange` →
  `commitRestoredModelChangeIfOwner`) and dropped for a viewer/blocked
  boot; the owner commits it once, after the claim and before the
  resume cap (the resume's record order) at every claim point
  (interactive boot, headless gate, `/session` switch, wire-serve).
- fix(cli): a stale viewer refuses composer input loudly instead of
  delivering it into a dead owner's mailbox — `viewerSendRefusal(lease)`
  names the dead owner, states the message was NOT sent and names the
  reopen route; the once-only stale notice is untouched.
- test(cli): two-phase viewer/owner model-binding byte tests, the
  stale-viewer send refusal IT, the refusal helper UT, and the
  source-wiring digest pinning the lease release inside
  `exitInteractive130` (gh-2889).
