---
type: fix
scope: ci
issue: 2893
---

- fix(ci): `ci-red` circuit-breaker issues now auto-reconcile on green
  recovery — `scripts/ci_red_reconcile.sh` (wired as `ci-green-reconcile`
  into `ci.yml`, `build-macos.yml`, `build-windows.yml`) subtracts the
  scopes PROVEN green by its own run (≥1 classified job, all `success`;
  `skipped` NEVER proves green) from every OPEN `ci-red` issue, narrows
  via trusted `mode:"replace"` markers on partial recovery and posts a
  receipt + closes on full recovery — strict `run_started_at` recency
  compare, author-gated (`github-actions[bot]` /
  `dmtools-factory-bot[bot]` / OWNER / MEMBER only), `pinned` /
  `needs-human` issues never auto-closed, best-effort (warns + exits 0 on
  any API failure). A stale blocker can no longer hold a release train
  after the scope demonstrably builds green again (#2886-class).
- fix(ci): `ci-red-report` classifies red runs before filing —
  `ci_red_scopes.sh classify-failures` routes pure wait/queue/signing
  timeouts (pre-stage wait, gh-2718 completeness gate, ci-sign
  provisioning, `cancelled` legs with zero failed steps) to
  `infra-or-queue`: the issue still files (the breaker must see the red
  scope) but carries `ci-red:infra` + `agent:skip` and NO `ai-teammate`
  assignee, so queue/host timeouts stop burning `dev` laps; any
  deterministic failure row keeps today's assignment.
- feat(ci): `mode:"replace"` marker support — `ci_red_scopes.sh marker`
  writes v2 replace payloads, the shared `active-scopes` fold (union
  default, replace snapshot) drives both the gate reader (legacy body
  fallback suppressed once a trusted replace exists) and the reconciler;
  untrusted-author markers are ignored entirely (cannot add nor clear a
  block).
