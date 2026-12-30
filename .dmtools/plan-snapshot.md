# gh-2872 — Release-train circuit breaker (plan)

Skip only the build/publication legs whose scope is blocked by an OPEN `ci-red`
issue; independent scopes keep running; fail-open on any infra/parse error;
fail-closed publication when any required-asset scope is blocked.

- [x] T1 `scripts/ci_red_scopes.sh` — scope classifier + marker writer helpers.
      what: canonical whitelist (macos windows linux web extension provenance
      publish quality-gate); name-rules→label-hint rules→unknown(fail-open);
      subcommands: classify-row / rows-to-scopes / names-to-scopes /
      filter-scopes / whitelist / marker.
      verify: `dart test test/ci_2872_ci_red_scopes_test.dart` (selector table,
      independence, unknown→empty, whitelist filter, marker JSON validity).
- [x] T2 `scripts/ci_red_gate.sh` — gate reader. what: list OPEN `ci-red`
      issues, union markers from bodies+comments, legacy fallback classifying
      the issue's "**Failed/cancelled jobs:**" line, per-scope GITHUB_OUTPUT
      booleans + blocked_scopes + blockers + publish_fail_closed, step summary,
      NEVER exits non-zero (fail-open), no issue writes. `--is-blocked S` mode.
      verify: `dart test test/ci_2872_ci_red_gate_test.dart` (stubbed gh:
      parser union, closed ignored, malformed warned, #286 legacy→macos,
      API failure→all false, injection-safe).
- [x] T3 ci.yml wiring. what: new `ci-red-gate` preflight job (tag/release arms,
      issues: read, 5m, fail-open); binaries platform row-gate step; web-spa/
      build-extension/windows-app/macos-app job-level scope skips;
      release-provenance + macos-app-gate + release-asset-smoke + installer-smoke
      + install-pin-bump + publish fail-closed skips; train-draft-guard blocked
      note; ci-red-report needs + marker writer.
      verify: `dart test test/ci_red_report_release_legs_guard_test.dart
      test/ci_2872_ci_red_gate_wiring_test.dart` (gate in needs+if of every
      scope-bound job; PR jobs untouched; assert_release_assets untouched).
- [x] T4 child + daily producers. what: build-macos.yml / build-windows.yml get
      a `ci-red-gate` job + all jobs gated on their scope; daily-publish
      cli/windows legs gate the dispatch step.
      verify: wiring test part 2 (`IT-CIRED-ENTRYPOINTS-*`).
- [x] T5 docs + changelog. what: docs/ci.md circuit-breaker section; changelog
      entry file.
      verify: `python3 scripts/check_changelog_entry.py --self-test` + entry
      file matches docs/agents/commits-releases.md conventions.
- [x] T6 full verification. what: dart analyze (changed files), the CI/release
      guard test cluster, broader suite subset; YAML parse of every edited
      workflow.
      verify: commands in the ledger below, all green.

## Decisions

- D1 marker: `<!-- fa-ci-red-scopes {"scopes":[...],"run":N,"jobs":[...]} -->`
  written by ci-red-report on issue create AND comment; scopes are classifier
  output (whitelist), never raw text; parser unions per open issue.
- D2 classifier: name rules first (macos/windows/linux/web spa/extension/
  sign release checksums|release-provenance/publish|vpinned|installer smoke/
  quality gate), then runner-label hints ONLY for unclassified names (macos-m5→
  macos, windows-*→windows, ubuntu-*→linux), unknown → no scope (fail-open warn).
  "Build native binaries" rows resolve via labels.
- D3 legacy fallback: no valid marker ⇒ classify the issue body's
  "**Failed/cancelled jobs:**" names (the current ci-red-report text shape);
  #286 fixture → macos only.
- D4 scope semantics: platform scopes (macos/windows/linux/web/extension) skip
  their own rows/jobs; ANY whitelisted blocked scope ⇒ publish_fail_closed=true
  (provenance + gates + publish + install-pin-bump + installer-smoke +
  asset-smoke + macos-app-gate skip; no partial release; assert_release_assets
  untouched). quality-gate scope → publication fail-closed only.
- D5 blocked-train drafts: train-draft-guard's existing skipped-publish-point
  rule deletes them (a blocked train is never rerunnable to publish — skipped
  jobs don't resurrect; next train = new tag = new draft). Warning names the
  blocked scopes. Skips stay `skipped` (never failure) ⇒ no ci-red spam.
- D6 entry points: gate job in ci.yml (tag push + release twins) + child guard
  in build-macos.yml/build-windows.yml + daily-publish dispatch-side check.
  No manual override (open question 3 default). build-mobile.yml unchanged —
  no ios/android scope in the scope table (fail-open), documented.
- D7 no `skipped`-collecting in ci-red-report (unchanged failure/cancelled only)
  ⇒ intentional blocked trains file nothing.

## Open questions

- Manual override: none in v1 (default); documented in docs/ci.md.
- build-mobile.yml (iOS/Android) not gated: no scope exists for those assets in
  the scope table; adding one is an owner decision (follow-up).
