# gh-2855 plan — oversized subagent replies spill to a real file

Feature: `reply`/`agent_message` body ≤ `maxReplyChars` (8000) → inline,
byte-identical. Over budget → full REDACTED text written to
`<cwd>/.fah/deliverables/<sessionId>/<sanitized-outputId>.md`; parent
envelope = bounded excerpt + existing agent:// status line + NEW
`[full report: <abs path> (N chars, M bytes)]` line. Pure-Dart `lib/` —
file writes via an injected writer seam; hosts wire it at the composition
root; null/failed write → truthful agent:// fallback, never a false path.

## Tasks

- [x] T1 — path helpers (pure): `sanitizeDeliverableFileStem(outputId)`
      (replace `[\\/:*?"<>|\r\n\x00-\x1f]` → `_`; `.`/`..`/empty → `_`;
      deterministic, single segment, traversal-free) and
      `deliverableRelativePath(sessionId, outputId)` =
      `.fah/deliverables/<sanitized sid>/<sanitized id>.md`.
      verify: new RED tests in test/task/deliverable_file_spill_test.dart
      (hostile ids `../x`, `a/b`, `/etc/passwd`, `..`, empty, CR/LF,
      control chars; canonical happy path; no separator survives).
- [x] T2 — writer seam + async persist: `DeliverableCapture` ctor gains
      `fileWriter` (`Future<String?> Function(String content, String
      outputId)` → absolute path or null). `deliverReply`,
      `deliverAgentMessage`, `captureSalvaged`, `persistCarriedReply`
      become async; `_persist` writes the file (redacted text only) after
      the fit pre-check, then records `filePath` on the record, meta and
      durable row; restore threads `filePath` back into meta. Write null/
      failure → filePath null, agent:// fallback intact (no false path).
      Kill switch (`autoSpill` false) → no writer call at all.
      verify: RED tests — spill writes canonical file with exact content
      (chars/bytes match), ≤cap writes nothing, writer-null fallback,
      durable row + `ensureRestored` restore filePath, report/report-2
      distinct paths.
- [x] T3 — envelope + render + defusing: `envelopeText` appends
      `[full report: <abs path> (N chars, M bytes)]` when filePath exists
      (excerpt budget = cap − status − path − separators; still fits cap;
      ends `…`); PARTIAL line names the path with PARTIAL status; fit
      check refuses (StateError before any record/meta/row) when the path
      cannot fit; `record.render()` appends `; full report: <abs path>`;
      `_defuseEnvelopeMarkers` in task_tool.dart defuses line-leading
      `[full report:` markers in untrusted child text.
      verify: RED tests — exact path line, excerpt budget, forged marker
      defused, oversized-path StateError, render suffix.
- [x] T4 — executor + bundle threading: `TaskExecutor.deliverableFileWriter`
      param → `_buildCapture`; `SubagentServices.deliverableFileWriter`
      field → `wireAgentCore` pass-through; shared host helper
      `writeDeliverableFile(env, sessionId, outputId, content)` in
      deliverables.dart (writeBinaryFile + absolutePath, null on
      failure/no session). await the carried-reply persist at
      task_executor.dart:503.
      verify: analyze green; executor-level IT — oversized child reply on
      a fake-LM run with a MemoryExecutionEnv-backed writer: file exists
      under `.fah/deliverables/`, parent notice carries the path, `read`
      on the path returns the full text.
- [x] T5 — CLI wiring: `agent_cli.dart` SubagentServices gains
      `deliverableFileWriter: (content, id) => writeDeliverableFile(
      coreToolEnv, session?.cachedId, id, content)`.
      verify: analyze; existing CLI wiring reg tests green.
- [x] T6 — app wiring: `flutter_app/lib/services/agent_service_host_builder.dart`
      wires the same helper with the app env + session id accessor.
      verify: `cd flutter_app && flutter analyze` (or dart analyze) green.
- [x] T7 — retention: `session_retention.dart` measures + removes
      `<cwd>/.fah/deliverables/<sid>/` with the session unit (same
      `cleanWorkspaceSpills` model + same cwd/sid guards; bytes ride the
      reported-not-counted workspace bucket).
      verify: RED tests in test/session_retention_test.dart — doomed
      session's deliverables dir removed, survivor's kept, outside-root
      untouched.
- [x] T8 — prompts: `prompts/task/report_size_contract.md` + `prompts/tools/task.md`
      # Report Size → parent reads the absolute file path (`read` tool),
      never asks the child to resend; chunking stays the no-spill
      fallback. Regenerate `lib/src/prompts/prompts.g.dart`
      (`dart run scripts/gen_prompts.dart`).
      verify: prompts_sync_test green.
- [ ] T9 — full gate: `dart format`, `dart analyze`, full `dart test`
      (final revision); no `dart:io` in lib/ (existing gate); REG suites
      (reply_auto_spill, deliverables, deliverable_tools, reply_delivery_
      guarantee, task_tool, retention) green.

## Decisions

- Marker wording (ticket OQ2): exactly `[full report: <abs path> (N chars, M bytes)]`.
- Envelope keeps the existing `agent://` status line as SECONDARY reference
  and adds the path line (ticket OQ3 allows this); render() names the path
  as suffix. Path appears once per block, agent:// preserved for back-compat.
- Writer seam contract: return the ABSOLUTE path on success, null on any
  failure/no-FS; never throw (defensive catch treats a throw as null).
- Fit check with the real path runs after the write but before any
  store/meta/durable record — refusal leaves an inert orphan file inside
  the deliverables dir (cleaned with the session), never a malformed
  pointer. (Absurd in practice: needs an ~8k-char cwd.)
- Sanitization replaces, never rejects-with-error: deterministic safe stem.
- Retention rides the existing `cleanWorkspaceSpills` workspace-sidecar
  model (no new knob in v1).
- `deliverReply`/`deliverAgentMessage` become async — public API change
  accepted (AC9; package is 0.0.0-dev, tests updated).

## Open questions

- App env instance for the writer: resolved at T6 from the builder scope
  (same decorated env the tools ride).
