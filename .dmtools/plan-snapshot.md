# gh-2894 plan — hard-ban CHANGELOG.md diffs on feature PRs

^- [x] **T1 — RED: rewrite guard tests for the new rule** (`test/ci_changelog_entry_guard_test.dart`)
  - what: update the generator-rewrite test to the hard-ban rule (no label → exit 1 + `git checkout origin/main -- CHANGELOG.md` hint); add UT-4 variants (`--labels changelog-regen` → 0; hand-edited + label → 1; `--allow-changelog-regen` → 0), E3 push-arm degradation pin (generator-exact, no label, no pr-context → 0), E1 (`no-changelog` + CHANGELOG.md edit → 1 with hint), UT-3 malformed-entry dry-run (→ 1), E2 dart-less PATH (::warning::, rc 0), REG-1 doc/ci.yml wiring pins.
  - verify: `dart test test/ci_changelog_entry_guard_test.dart` → UT-1 / UT-3 / flag / E2-warning tests FAIL exactly as predicted in outputs/rca.md; pre-existing tests stay green.

^- [x] **T2 — GREEN: implement the ban in `scripts/check_changelog_entry.py`**
  - what: `--allow-changelog-regen` flag; `changelog-regen` label; hard ban on `CHANGELOG.md` for pr-context runs (exact actionable message); push/dispatch degradation to `_regenerated_equals`; entries add/modify → `gen_changelog.dart --write-changelog` dry-run in the existing temp-dir helper (fail on gen errors, `::warning::` when dart missing); refactor gen invocation into `_gen_in_tmp`; update module docstring; update `--self-test` cases (regen-label pass, ban fail, flag pass, malformed-entry dry-run fail gated on dart presence).
  - verify: `python3 scripts/check_changelog_entry.py --self-test` → PASS; `dart test test/ci_changelog_entry_guard_test.dart` → all green.

^- [x] **T3 — docs & wiring aligned**
  - what: `docs/agents/commits-releases.md` changelog bullet → entry-only rule (never run `--write-changelog` / stage `CHANGELOG.md` on a PR branch; `changelog-regen` label / `--allow-changelog-regen` retains byte-equality); `.github/workflows/ci.yml` guard-step comment updated; AGENTS.md changelog bullet tightened (size ceiling ≤300 lines respected).
  - verify: REG-1 assertions in the dart test pass (docs state the rule; ci.yml passes `CHANGELOG_LABELS` + runs the guard + self-test).

^- [x] **T4 — full suite on the final revision**
  - what: run the repo unit suite once on the frozen final tree; report failures not caused by this change.
  - verify: suite command exits 0 (or only pre-existing failures, reported); `git status` reviewed; outputs/response.md written.

## Decisions
- Degradation instead of commit-trailer detection for E3: push/dispatch arms have no label context, so a touched `CHANGELOG.md` without the regen allowance falls back to the existing byte-equality check — same fail-safe direction as the `no-changelog` waiver (over-notify, never false-red main). Hand wording still fails everywhere.
- Entries dry-run key: `ENTRY_RE` paths with status A **or M** (AC3 "adds/edits"); D-only (own-entry housekeeping) doesn't need a compile.
- The byte-equality `_regenerated_equals` path is retained verbatim under the escape hatch — no new verification semantics.
- E2 test sanitizes PATH to `/usr/bin:/bin` so `shutil.which("dart")` misses (dart lives in the flutter cache dir here).

## Open questions
- None (ticket pins all open points; `--allow-changelog-regen` flag name and `changelog-regen` label name are specified in the ticket).
