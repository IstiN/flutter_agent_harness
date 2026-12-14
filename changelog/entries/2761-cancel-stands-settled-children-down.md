---
type: fix
scope: task
issue: 2761
---

- fix(task): `task_cancel` now stands a settled child down (gh-2761) — a
  `completed` child whose inbox still held unread mail used to resurrect
  forever via the wake-on-mail sweep while cancel only ever answered
  "already completed". Cancel on a terminal row (tool and `/tasks cancel`)
  now cancels any in-flight wake-run, drains the pending inbox mail into
  the host-visible `read/` log (undelivered, never lost) and tombstones
  the row `aborted`, which no wake, `task_send` or `task_resume` can
  lift. A stand-down tombstone also outranks the cancelled wake-resume's
  settle (the row stays `aborted`, never flips back to failed-resumable),
  and `task_status` renders `running via mail wake` for a queued-mail
  resurrection so a zombie loop is visible as such.
