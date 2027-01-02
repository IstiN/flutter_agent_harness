---
type: fix
scope: ci
issue: 3212
---

- fix(ci): the daily auto-publish report stops filing per-leg failure
  issues for a whole-run cancellation (gh-3212): a `workflow_dispatch`
  killed ~12s in (plan job cancelled mid-checkout, 7s of a 20m ceiling)
  cascaded `cancelled` into every never-started leg, and the report job
  filed a plan issue + five leg issues (gh-3209/3210/3212/3213/3215) from
  one operator cancel. When `PLAN_RESULT == cancelled` and the plan job's
  elapsed is far below its own `timeout-minutes` ceiling, the guard files
  nothing, renders every leg as never-started fall-out and exits 0 — a
  cancelled run records no green baseline, so the next daily re-runs
  everything.
- fix(ci): a cancelled plan job suppresses the never-started legs' filings
  even when the plan kill is genuine (at/near its own timeout ceiling —
  the gh-147 time-bomb class): the plan issue still files, the legs (all
  `needs: plan`, zero executed steps) never had a defect to file.
  Unresolvable jobs-API data keeps the loud pre-guard behavior.
