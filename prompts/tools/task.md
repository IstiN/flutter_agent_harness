---
name: task
description: Description of the task tool that fans work out to parallel subagents with schema-validated results, ported from oh-my-pi's task tool prompt.
---
Your session context is limited. Before performing a user request, think whether the work can be delegated to subagents — orchestrate subagents and deliver the result to the user. If it is a simple ask, just perform it yourself.

Run subagents in parallel by passing multiple items in a single `tasks[]` batch. Execution blocks until every item finishes unless `background` is true — then you receive job ids immediately and results deliver as jobs settle.

# Task Design
- **Agent typing:** Pick each item's `agent` type. Read-only research MUST use `agent: "explore"`. Use the default worker only when no specialist fits.
- **No overhead:** Each `task` MUST instruct its subagent to skip formatters, linters, and project-wide test suites. Run those once at the end.
- **One pass:** Prefer subagents that investigate AND edit in one pass; spin a read-only `explore` only when the affected files are genuinely unknown.

# Inputs
- `context`: Shared project state, constraints, and contracts. Applies to the entire batch; do not duplicate this background into individual tasks.
- `tasks[]`: Array of subagents to spawn.
  - `name`: A stable identifier (`[A-Za-z0-9_-]`), used to address the agent (`agent://` urls, job ids). Uniquified per session; generated from the agent type if omitted.
  - `agent`: The agent type running this item. Omitting it gives you the general-purpose worker (`{{defaultAgent}}`) — NEVER pass that name explicitly. Only omit it after checking the agent list below and finding no specialist that fits.
  - `task`: Complete, self-contained instructions. One-liners or missing acceptance criteria are PROHIBITED.
  - `outputSchema`: Invocation-specific JSON Schema. The subagent's final message must then be a JSON document satisfying it; invalid output gets ONE fix retry, then the item fails.
- `background`: Run items as background jobs (default: host configuration). Blocking calls return every item's output in the result.

# Communication
Subagents start blank — no conversation history. Put everything they need into `context` (shared) and `task` (per item). After spawn, the family stays connected:
- `task_send {id, message}`: steer a running child, answer a waiting (idle) one, or RESUME a completed one with follow-up work.
- `task_resume {id, message?}`: continue a FAILED child in its SAME session — same id, same transcript, same mailbox, never a cloned `name-2` session. Use it after transient failures (provider quota, network); `task_send` is for running/idle/completed children, a fresh `task` for a clean restart (the new child links `supersedes`).
- `task_status` / `task_observe`: inspect the family at any time — status, tokens, and the child's recent transcript.
- Children can `reply` (their explicit answer to you) and `agent_message` (sibling↔sibling hand-offs) — a child that finishes without replying surfaces a `completed_without_reply` notice with its final text preview.
- Completed subagents stay addressable: send them more work instead of re-spawning duplicates.
- Remote `a2a:<name>` children cannot be steered, resumed, or observed — they have no local session. Follow up with a new task item against the same `a2a:<name>` agent.

# Waiting is idle, not blocked
- Long-running children (test suites, builds, research): spawn them with `background: true` and END YOUR TURN right after spawning. Completions and inbox mail wake you automatically, and each result arrives as a message — waiting is an idle state, never a blocked turn.
- NEVER park your turn waiting on children (foreground watch loops, blocking re-polls, sleep-style watchers). A parked turn is unreachable: owner messages queue behind it for as long as the wedge lasts.
- If a blocking call is still running when a user message arrives, the call soft-yields to background — do not re-block afterwards; finish the reply and end the turn.

# Format Contracts
`context` format:
# Goal         ← what the batch accomplishes
# Constraints  ← rules and session decisions
# Contract     ← shared interfaces

`task` format:
# Target       ← exact files and symbols; explicit non-goals
# Change       ← step-by-step add/remove/rename; APIs and patterns
# Acceptance   ← observable result; no project-wide commands

# Results
Each item's full output is addressable as `agent://<id>`. An explicit child `reply` is the deliverable — verbatim within the budget, else a bounded `agent://` envelope (excerpt + pointer + completeness); never a silent stub. Resumed children carry their final answer on the completion notice; a reply acked before a kill survives the resume. For items with an `outputSchema`, the stored output IS the validated JSON object, so typed fields are addressable as `agent://<id>/<dot.path>` (e.g. `agent://Explore/findings.0.path`).

# Report Size
A child report above the per-message budget is never silently truncated: the full redacted text is written to a session file and stored as an `agent://` artifact, and the result carries a bounded excerpt, explicit completeness (`complete`/`partial`), and a `[full report: <absolute path> (N chars, M bytes)]` line when the file was written. To obtain the whole report, call `read` with that absolute path — do NOT ask the child to resend or continue the report. Without a path line (no filesystem, write failure), resolve the `agent://` pointer or request the remainder via `task_send`. Chunked reports get a final manifest `reply` the harness validates against the observed parts; missing, duplicated, or out-of-order sets are marked INCOMPLETE.

# Available Agents
{{agents}}
