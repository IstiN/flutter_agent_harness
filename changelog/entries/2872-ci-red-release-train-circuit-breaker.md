---
type: feat
scope: ci
issue: 2872
---

- feat(ci): the release train now carries a `ci-red` circuit breaker —
  while an OPEN issue labelled `ci-red` reports a failing scope, a
  scope marker written by `ci-red-report` (hidden
  `fa-ci-red-scopes` JSON, normalized by one shared classifier table)
  makes the `ci-red-gate` preflight skip exactly that scope's legs: a
  macOS blocker stops the macOS binary rows, the macOS app pre-stage
  wait and the `build-macos` dispatch while the Linux/Windows/web legs
  keep building, and vice versa. Skips stay green (`skipped`, never
  `failure`) so a blocked train files no new issue and no comment.
- feat(release): publication is fail-closed while any required-asset
  scope is blocked — `release-provenance` signing/public flip and its
  gates (`macos-app-gate`, `release-asset-smoke`, `installer-smoke`,
  `install-pin-bump`, `publish`) skip with the explicit blocked reason,
  so no partial release is ever signed or published; the staged draft
  is reclaimed by the train-draft-guard. The legacy marker-less #2866
  issue already blocks `macos` via the body fallback; the breaker is
  fail-open on any API/parse outage (warn + run everything) and never
  touches PR validation.
