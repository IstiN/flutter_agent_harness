---
type: fix
scope: release
issue: 2848
---

- fix(release): gh-2848 daily-publish watcher correlates the dispatched child run from
  the `gh workflow run` dispatch response first (the created run's URL — our run by
  construction), so a GitHub run-list index lag can no longer fail a leg with
  "dispatched run never appeared" while its child is already building; the #343
  (title, createdAt-window, newest) list correlation stays as the fallback for
  endpoints that answer 204 with no details, and the failure diagnostic now names the
  missing response URL.
- fix(ci): `scripts/shard_files.py` `file_has_tag` strips triple-quoted string
  literals before matching `@Tags` — a fixture string (e.g. a test embedding a
  sample tagged file) no longer phantom-tags a file into a tag-filtered shard
  selection, where it ran zero tests and turned a #2331 loader drop into an
  unrecoverable shard red.
