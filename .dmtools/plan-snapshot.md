# gh-2761 plan — task_cancel must stand down a completed child with live mail

## Root cause (short)

A completed child whose inbox still holds mail is re-woken on every sweep
tick (`wakeChildrenWithPendingMail` wakes `{completed, idle}`), and
`task_cancel` short-circuits on terminal rows (`subagent_tools.dart:156`,
`cancelSubagentWithoutJob`) without touching the mailbox or the executor —
so there is no way to stand the child down; it resurrects forever.

## Tasks

- [x] T1 — RED tests: `task_cancel` / `cancelSubagentWithoutJob` on a
  terminal child with pending inbox mail stand it down (row aborted, mail
  drained/undelivered, sweep never re-wakes, task_send refuses).
  verify: `dart test test/task/subagent_identity_test.dart test/task/subagent_lifecycle_test.dart test/task/task_tool_test.dart --plain-name "stand"` → new tests FAIL.
- [x] T2 — `SubagentManager.standDown(id, {source})`: drain pending inbox
  (fabric inbox→read, in-process queue cleared), tombstone `aborted` with a
  stand-down error line; return dropped count.
  verify: dart analyze + T1 manager-level tests green.
- [x] T3 — tools: terminal job branch of `task_cancel` and the terminal
  branch of `cancelSubagentWithoutJob` cancel an in-flight wake-run
  (`executor.cancelInFlight`) and call `standDown`; honest idempotent text
  when nothing to stand down.
  verify: T1 tool-level tests green.
- [x] T4 — executor: a stand-down tombstone outranks every settling resume
  (`_updateSubagentStatus` guard) and a resume booting into an aborted row
  bails before session IO.
  verify: new executor test — cancel mid-wake settles aborted, never failed.
- [x] T5 — task_status renders the wake-run distinction: resume source
  stamped on the handle (`lastResumeSource`, persisted additively);
  `statusLine` shows `running via mail wake` while a wake-resume runs.
  verify: statusLine unit test + full suite green.
- [ ] T6 — full suite + analyze/format; RCA, response.md.
  verify: `dart analyze` clean; `dart test` green (deterministic suite).

## Decisions

- Reuse `SubagentStatus.aborted` for the stood-down row instead of a new
  enum value: the ticket's own fix #2 ("make completed-and-canceled behave
  like aborted") — mail refusal, resume refusal and the non-wakeable sweep
  set all come free.
- Drained fabric mail moves inbox→read (`FileMessagingRepository.drain`):
  no lost-mail violation, stays visible in the host UI.
- The existing issue-#332 contract stays: a cancel of a LIVE resume on a
  non-terminal row still settles failed-resumable; only terminal rows gain
  stand-down.

## Open questions

- none blocking.
