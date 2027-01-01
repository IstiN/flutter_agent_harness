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
- ci(actions): the gh-274 Gradle classpath prewarm
  (`.github/actions/android-gradle-build-retry`) now rides out 404-class
  outage windows too — Gradle caches artifact-missing verdicts per
  repository for 24h, so plain `./gradlew help` retries answer from the
  poisoned cache instead of re-querying (this PR's own red Android job,
  run 53042051019: `trove4j` never re-resolved after Maven Central
  recovered). Prewarm attempts 2–5 resolve with `--refresh-dependencies`;
  attempt 1 stays plain (warm-runner fast path + the first touch that
  fills the cache). Build-loop retry semantics (gh-2736) unchanged.
