---
type: fix
scope: ci
issue: 3210
---

- fix(ci): the daily-publish report stops fanning a whole-run cancellation
  out into per-leg "leg failed" issues (gh-3209/3210/3212/3213/3215 were
  five issues filed from ONE operator kill of run 53260765343) — when the
  run's own jobs API shows two or more jobs cancelled together FAR BELOW
  their own timeout-minutes ceilings, every per-leg `cancelled` verdict is
  classified as spillover: rendered in the summary as `⚠️ cancelled (whole
  run)`, no issue filed, none closed, and the report stays green-neutral
  with a loud notice. Jobs AT their ceiling are genuine self-timeouts (two
  legs can hit their own timeouts in one run during a shared external
  outage) and keep filing the gh-1478 digest, and genuinely failed legs in
  the same run still file and redden the report.
