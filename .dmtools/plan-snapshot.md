# gh-2918 plan (working copy)

- [x] T1 RCA + plan committed (`outputs/rca.md`, `.dmtools/plan-snapshot.md`).
  verify: `git log --oneline -1` shows `gh-2918: plan`.
- [x] T2 RED test `test/ci_2918_pr_size_projection_test.dart`.
  what: guard tests for the projection gate (v1.0.937 RED arm, post-reseed arm,
  mapping units, semantics parity, reseed byte-exactness, workflow-shape pins).
  verify: `dart test test/ci_2918_pr_size_projection_test.dart` fails with
  ProcessException naming the missing `scripts/size_project_pr.py` (the predicted
  first failure — script does not exist yet) and NOT any other way.
- [x] T3 `scripts/size_project_pr.py` (check/project/reseed/selftest; imports
  size_manifest, never edits it).
  verify: `python3 scripts/size_project_pr.py selftest` PASS; the RED test's
  projection arms green; `python3 scripts/test_size_manifest.py` still PASS.
- [x] T4 Reseed `fa-macos-arm64.tsv`, `fa-macos-x64.tsv`, `fa-ios.tsv` via the
  script (byte-exact `write_baseline` shape).
  verify: round-trip test green; committed floors contain exactly the smart_turn
  rows; `git diff --stat` shows only the three tsv files.
- [x] T5 ci.yml wiring: `appsize` classifier arm (fail-safe line separate — the
  pinned `failing safe: ... extsize arms run` string stays intact), new
  `app-size-projection` job after `extension-size-gate`, quality-gate
  needs+echo+R_APP_SIZE+kv+platform case, static job += projection selftest.
  verify: workflow-shape guard tests green; `python3 -c "import yaml; yaml.safe_load(open('.github/workflows/ci.yml'))"` parses.
- [x] T6 Docs + changelog: `docs/agents/quality-gates.md`, `docs/ci.md`,
  `changelog/entries/2918-pr-size-projection.md` (CHANGELOG.md untouched).
  verify: `git diff --name-only` shows no CHANGELOG.md.
- [ ] T7 Full suite chunked (memory n_1052: 4× unit shards + 3× integration
  shards), `dart analyze`, `dart format` on touched dart files.
  verify: all shards exit 0 (or pre-existing failures named in response.md).

## Decisions
- Projection runs the REAL `size_manifest.py check` on a materialized sparse tree —
  zero semantic drift, `size_manifest.py` stays byte-unmodified (the tag-train gate
  and its pinned tests stay intact).
- Compile proof: pin the EXISTING ci.yml `build-macos` (debug) leg (path-triggered,
  blocking, gh-2817 lineage) with the new workflow-shape guard instead of adding a
  duplicate leg.
- Reseed in-PR: the v1.0.937 asset is already merged upstream and ships; floors move
  via the documented reseed escape hatch (upstream PR #2911 did the same after the
  fact). Guard tests pin the pre-reseed shape (reconstructed from committed floors
  minus the smart_turn rows) as the failing case.
- iOS floors included: same derivable-asset inputs, same projection (ticket: "apply
  the same check to fa-ios.tsv if derivable" — it is, assets bundle byte-identically).
  The iOS release gate's `--forbid` deny-list patterns ride the projection invocation
  for parity (one enforcement rule).
- `pubspec*`/`lib/**` stay in the classifier trigger set (ticket lists them) even
  though pure-Dart deltas are not byte-projectable: the leg then prints the explicit
  coverage note and passes — the note is the honest boundary marker, the compile leg
  + tag train remain the backstop for non-projectable weight.

## Open questions
- None blocking. (If maintainers prefer the projection to hard-fail on
  non-projectable paths, that is a one-line policy flip in the script's
  coverage-note path.)
