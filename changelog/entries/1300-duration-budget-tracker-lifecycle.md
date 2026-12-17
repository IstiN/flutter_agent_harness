---
type: ci
scope: ci
issue: 1300
---

- ci(duration-budget): stop validation branches from creating or closing
  repository-global optimization issues. Both PTY and hostile channels now
  update or reopen one canonical tracker per label, and green main closes a
  tracker only after its linked fix PR has merged, preventing the
  auto-close/re-file cycle that produced duplicate factory issues and PRs
  (#2777, #2780, #2783).
