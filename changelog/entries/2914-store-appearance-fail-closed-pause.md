---
type: fix
scope: ci
issue: 2914
---

- fix(ci): the deferred store-appearance check stops filing false-premise
  absence stubs while publication is deliberately fail-closed — it now
  probes `scripts/ci_red_gate.sh` (the same `publish_fail_closed` flag the
  ci.yml publish jobs consume) before its issue lifecycle: while an open
  `ci-red` blocker covers a whitelisted publication scope, tag trains
  legitimately skip their store submits, so the planner stays read-only on
  absent verdicts (no stub create / in-place update / supersede), existing
  closers still resolve a version that appears during the pause, and the
  run exits 0 with `publish_blocked` + blocker names recorded in the
  result JSON and step summary instead of going red. The probe fails OPEN:
  any gate read error keeps absence stubs armed, so suppression can never
  hide a real absence. Composes with the gh-2912 leg-dispatch guard — a
  day where no leg dispatched was already report-only; a day where legs
  dispatched but publication was blocked now is too.
