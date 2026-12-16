---
type: ci
scope: ci
issue: 1300
---

- ci(duration-budget): stop validation branches from creating or closing the
  repository-global optimization issue. Red main runs now update or reopen one
  canonical tracker, and green main closes it only after the linked fix PR has
  merged, preventing the auto-close/re-file cycle that produced duplicate
  factory issues and PRs (#2777, #2780, #2783).
