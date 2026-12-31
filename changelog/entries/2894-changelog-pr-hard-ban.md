---
type: ci
scope: release
issue: 2894
---

- ci(release): feature/bug PRs are HARD-BANNED from committing
  `CHANGELOG.md` (gh-2894 — a generator-exact copy aggregates the union of
  `changelog/entries/*` and goes stale after every sibling merge, forcing
  gh-2463 rework laps). Fix hint: `git checkout origin/main -- CHANGELOG.md`.
- The `changelog-regen` label / `--allow-changelog-regen` flag keeps the
  release-time byte-equality path; push/dispatch arms without PR-label
  context degrade to the same byte-equality check (merged regeneration
  commits never false-red main).
- Entries added/edited on a PR are dry-run-compiled through
  `gen_changelog.dart` in a temp dir (broken frontmatter reds the PR;
  dart-less lint containers get a `::warning::` while the bans stay hard).
