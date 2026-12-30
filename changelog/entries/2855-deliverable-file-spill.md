---
type: feat
scope: task
---

- feat(task): oversized subagent replies spill to a REAL session-scoped
  file — a `reply`/`agent_message` body over `maxReplyChars` (default
  8000) is written in full (redacted) to
  `.fah/deliverables/<sessionId>/<sanitized-outputId>.md`, and the
  parent envelope carries an explicit
  `[full report: <absolute path> (N chars, M bytes)]` line the parent
  `read`s instead of an unresolvable `agent://` pointer (gh-2855).
- fix(task): replies within the budget stay inline byte-identically with
  no file and no pointer; a failed or unwired file write degrades
  truthfully to the `agent://` artifact fallback (never a false path);
  the chunk fallback and the `subagents.replyAutoSpill` kill switch are
  unchanged.
- security(task): report text is redacted BEFORE the file write (no
  unredacted bytes on disk), hostile report ids sanitize to one safe
  filename segment under the deliverables dir, and forged
  `[full report: …]` lines inside child text are defused at the notice
  layer.
- chore(retention): session retention removes
  `<cwd>/.fah/deliverables/<sid>/` with the session unit (same guards
  and reporting as the spills dir).
