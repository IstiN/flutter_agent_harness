# gh-2842 plan — [daily-publish] testflight leg failed (mint refused on RED same-sha train)

## Root cause (verified live)
1. v1.0.914's tag train is RED: CI run 52036945457 failed on the two gh-2718
   macOS-app-set jobs because its dispatched build-macos producer run
   52039708539 died on the fa-m5 hdiutil instant-EBUSY wedge (gh-2841).
2. `scripts/release_tag_mint.sh` (AC4/E5) refuses to mint v1.0.915 on the same
   sha (7e3d88e) while the latest tag's train is RED — fail-closed by design.
3. The refusal's own prescription — "recovery is a rerun of the failed run" —
   is executed by NO automation, so the red state is sticky across daily ticks:
   every leg re-fails and re-files (gh-2842 + gh-2843 same refusal, same day).
   The rerun converges GREEN without the Mac: re-running the failed jobs of
   52036945457 makes macos-app probe the PUBLISHED v1.0.914 release →
   `published-immutable` (rc 0) → macos-app-gate passes ("not this train's
   miss") → train green (release_macos_app_assets.sh:357/523).

## Tasks
- [ ] T1 protocol: scope_estimate.json + this plan + `.dmtools/plan-snapshot.md`
      committed (`gh-2842: plan`).
      verify: git log shows the plan commit; files exist.
- [ ] T2 `outputs/gh-2842/rca.md` (format per output_rules.md).
      verify: file exists with Root cause / Impact / Fix approach.
- [ ] T3 RED: new behavioral guard test `test/ci_2842_mint_train_recovery_test.dart`
      (bare-origin + gh-stub fixture, ci_2830_tag_train_gate_test.dart style) pinning:
      (a) RED train + rerun converges green → mint PROCEEDS (tag pushed, no refusal);
      (b) RED train + rerun still red → refusal (exit ≠ 0, no push) naming the attempted recovery;
      (c) rejected rerun → unchanged refusal;
      (d) IN-FLIGHT train → unchanged refusal, NO rerun attempt (gh-1903).
      verify: `dart test test/ci_2842_mint_train_recovery_test.dart` RED at the
      predicted site (mint proceeds never happens / no `gh run rerun` in gh.log).
- [ ] T4 GREEN: implement the recovery in `scripts/release_tag_mint.sh` — add
      `databaseId` to the train query; on the RED branch arm
      `gh run rerun <newest failed push run> --failed`, bounded watch
      (RELEASE_TRAIN_RECOVERY_TRIES × RELEASE_TRAIN_RECOVERY_SLEEP), re-probe,
      then the unchanged in-flight/red refusals; green → mint proceeds.
      verify: T3 suite GREEN; existing suites untouched.
- [ ] T5 related suites: ci_2830_tag_train_gate_test, release_tag_mint_test,
      release_attach_or_create_mint_test, release_lazy_draft_mint_test,
      ci_2830_train_gate_test, release_flow_race_test.
      verify: all pass.
- [ ] T6 live recovery of the incident (the actual unblock):
      `gh run rerun 52036945457 --failed` → v1.0.914 CI green; then rerun the
      failed release jobs of leg children 52062395491 (testflight),
      52062394019 (play), 52062393375 (windows) → legs green.
      (cli child 52062418864 needs the fa-m5 Mac restart = gh-2843/gh-2841
      owner infra — out of scope here.)
      verify: `gh run list --branch v1.0.914` CI green; leg runs green.
- [ ] T7 full suite once on the final revision + `outputs/gh-2842/response.md`.

## Decisions
- Recovery lives in the mint script (the single choke point every blocked leg
  flows through), not the plan gate — it executes the refusal's own
  prescription at the exact blocked site, mirroring verify_pubdev_release.sh's
  established `gh run rerun --failed` + bounded-watch pattern.
- Never cancel anything (gh-1903); rerun rejected → fall through to the
  unchanged refusals (fail-closed preserved).
- Default-on (no opt-in env): the deadlock class recurs on every quiet-main
  day; the pubdev leg's recovery is default-on too.

## Open questions
- None. The duplicate-train short-circuit (E5) makes the post-recovery v1.0.915
  mint a green leg whose staged draft is cleaned by the train's own
  train-draft-guard — doctrine-consistent, nothing publishes twice for a sha.
