---
type: feat
scope: agent
---

- feat(agent): the anti-poll guard (gh-2495) — the sibling of the
  gh-2461 identical-call loop guard for the poll loop whose calls are
  all DISTINCT: a `bash` sleep/echo no-op tick plus `bash_job`
  status/output reads whose job ids vary every cycle (factory run
  46186528757: 201 ticks, 214 job reads, ids sh-1…sh-213) produced no
  byte-identical streak, so nothing fired while each cycle burned a
  full-history model turn. The guard tracks consecutive UNCHANGED poll
  cycles (same poll shape, job-id-normalized result text unchanged);
  after 3 it injects one enveloped `<system-notice>` steering the agent
  to end its turn (the headless drain / idle-wake re-enters when a job
  settles) or arm ONE shell-side watcher with a break condition; after
  6 the run ends with an honest `StopReason.error`. New output, a
  substantive call, a text answer, or a user/steering message resets
  the streak; the guard folds only turns the identical-call verdict
  leaves undelivered, so a call can never earn two notices.
- config(agent): `AgentLoopConfig.antiPollNoticeThreshold` (default 3,
  ≤ 0 disables the guard) and `antiPollAbortThreshold` (default 6, 0
  disables the abort) — same shape as the gh-2461 thresholds.
