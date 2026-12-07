---
type: feat
scope: fa-ui
issue: 2668
---

- feat(fa-ui): the chat transcript can now update its one streaming row
  incrementally instead of reprojecting the whole history per token
  (gh-2668). Hosts opt in by implementing the new `FaChatDeltaSource`
  capability (snapshot `revision` + broadcast `Stream<FaChatDelta>` of
  `append`/`update`/`remove`/`batch`/`reset` envelopes with stable message
  ids); `FaChatScreen` then drives the transcript through the new
  `FaChatTranscriptSynchronizer`, which after the initial snapshot applies
  single-row deltas through an O(1) id index — no whole-list mapping,
  projection, hashing, or prefix diff on the streaming path, and
  instrumentable via the new content-free `FaChatHost.onDeltaDiagnostic`
  events (operation type, revision, row id, row counts, timing — never
  message text). The revision handshake queues events that arrive during
  the snapshot read, drops already-applied revisions idempotently, and
  recovers from unknown ids, revision gaps, or malformed deltas through
  exactly one fresh snapshot (bounded — no reset storm); `reset`
  re-baselines across session switches, `batch` carries history paging and
  compaction, and notice runs regroup with run-local recomputes only.
  Hosts without the capability keep the legacy whole-list snapshot path
  with identical rendering (all existing suites pass unchanged), and
  seeded randomized parity tests (20 scripts × 60 operations) pin the
  delta path to the same ordered transcript as the snapshot path —
  including notice-run splits/merges, replays, and gap recoveries.
