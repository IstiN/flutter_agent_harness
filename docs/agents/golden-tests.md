# Golden tests are MANDATORY for UI work

> Moved verbatim from `AGENTS.md` (gh-2181 — the slim-AGENTS.md card). Canonical reference; the slim AGENTS.md carries the one-line summary and points here.

## Git LFS is required for golden pixels

Golden PNGs under `flutter_app/test/goldens/`, `packages/fa_ui/test/**/goldens/`,
and the committed `test/integration/screenshots/omp_ref/` references are Git
LFS objects. Install [Git LFS](https://git-lfs.com/) once (`brew install
git-lfs` on macOS), then run `git lfs install`. A normal `git clone` now
materializes the PNGs automatically; no bucket credentials or extra secrets
are needed.

For an existing checkout, or after fetching a branch that changed goldens:

```bash
git lfs pull
```

A clone made without `git-lfs` can fail checkout with a missing
`git-lfs filter-process` error. A clone made with `GIT_LFS_SKIP_SMUDGE=1`
instead contains small text pointers, not pixels. In either case install Git
LFS, run `git lfs install && git lfs pull`, and then rerun the tests.
`python3 scripts/check_goldens.py --quick` also detects pointer-only files and
prints this remediation instead of attempting a misleading pixel comparison.
`git lfs ls-files` lists tracked pointers; `git lfs fsck` verifies materialized
objects.

After `--update-goldens`, review the actual materialized PNGs as before and
`git add` the changes. The scoped `.gitattributes` clean filter converts them
to LFS pointers automatically—never edit pointer files by hand and never run
`git lfs migrate` on shared history. The `golden-regen` factory uses the same
filter and rejects any staged golden PNG that is not an LFS pointer.

Root-level `test/integration/screenshots/*.png` files are different: they are
runtime PTY outputs, not committed baselines. They are gitignored and uploaded
as the existing `cli-visual-screenshots-pr` and
`cli-visual-settings-screenshots` CI artifacts. Only the `omp_ref/` reference
twins remain committed.

## Golden tests are MANDATORY for UI work

Any change to `flutter_app/lib/` UI code is INCOMPLETE until its golden
tests are done right:

1. **Coverage first.** New widget file → tests in
   `test/goldens/<area>_golden_test.dart` + map entry in
   `golden_guard_test.dart` (hard-fails otherwise). Changed visuals →
   regenerate affected snapshots.
2. **Real fonts.** `setUpAll(ensureGoldenFonts)` in every golden file;
   placeholder-box glyphs = garbage, redo.
3. **Full frames.** Snapshots are marketing material: full app frames
   (`goldenSizeDesktop` 1280x800, `goldenSizePhone` 390x844) with realistic
   content — never a widget floating on black void.
4. **Determinism.** Fixed data/timestamps, existing-test fakes, no
   network/engines/infinite animations.
5. **Eyes on pixels.** After `--update-goldens`, OPEN every changed PNG
   (no tofu, no overflow, legible buttons/icons) before committing.
6. **Green gate.** `flutter test test/goldens` passes; pre-commit runs it +
   `scripts/check_goldens.py` (which also hard-fails on ORPHAN snapshots —
   committed PNGs no test references; delete stale files, never let them
   rot in git history).

## CI verification and automatic baseline repair

The local workflow above is unchanged: regenerate deliberately, open the PNGs,
and run the suite before handing work off. For CI repair, the `ci.yml`
`golden-regen-arm` job adds the `golden-regen` label automatically to
same-repo PRs whose validated diff touches app or shared paths; you can also
add it manually. The arm is drift-driven: it watches the informational macOS
comparison, and whenever that comparison fails on any validated head — the
first or a later push — it removes and re-adds the label so `golden-regen.yml`
re-runs on exactly that head. The workflow verifies the committed baselines
on the same `macos-m5` capture platform and pinned-font environment first. A
green verify produces no artifact and no commit. A red verify re-captures and
uploads the baselines, then a same-repo commit-back job copies only
`flutter_app/test/goldens/goldens/` to the PR branch and commits changes as
`ai.teammate` with the `[golden-regen]` tag.

That tag suppresses only another regen on the auto-commit head; to re-capture
on such a head, push a new commit first, then remove and re-add the label
(an automatic re-arm on a `[golden-regen]` head is skipped by the loop
guard, never loops). The push uses
`RELEASE_PAT`, so all other CI still validates it. Fork PRs never receive a
push, and the job never targets `main` or force-pushes. Linux runs no golden
REG comparison: the legacy `ci.yml` macOS comparison is informational and
non-blocking, while `golden-regen.yml` is the authoritative macOS verify and
repair path. Always inspect an auto-committed PNG diff before merge — CI can
refresh pixels, but cannot judge whether the new rendering is correct.
