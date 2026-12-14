# gh-2764 plan — CLI session ownership + coherent attached viewers

- [x] T1 Composition root (AC1/REG-1): inject `leaseStore: FileSessionLeaseStore(env: cliEnv)` into the `AgentCliConfig(...)` built in `bin/fah_runapp.dart`; add a hermetic source-grep composition test so removing it fails.
  - verify: `dart test test/bin_main_wiring_reg_test.dart` (new lease entry) green.
- [x] T2 Lease tty metadata (AC3/AC9): optional `tty` on `SessionLease` (json round-trip, unknown-field tolerance kept); CLI passes it via `AgentCliConfig.leaseTerminal` wired in bin from `TTY`; banner renders `tty <x>` or `tty unknown`; `sanitizeOneLine()` strips ANSI/control chars from all banner fields.
  - verify: `dart test test/session/attach/session_lease_test.dart`.
- [x] T3 Actionable viewer banner (AC3): `viewerBannerText` + session id/path, host/pid/tty, mailbox note, and both new-session routes (`fa` bare / `/reset`); stale variant names close/reopen; callers pass `sessionPath`.
  - verify: `dart test test/cli/agent_cli_viewer_test.dart`.
- [x] T4 Two-phase open (AC1/IT-5): defer `capResumedContext` until after the lease claim in `run()`, `runHeadless()`, wire-serve boot, and the `/session` switch; viewers never cap (`resumeCapPending` gate).
  - verify: new IT test — over-window session + live foreign lease → zero summarizer calls/compaction; free lease → cap runs once after claim.
- [x] T5 Central viewer capability gate (AC2/UT-5/E10): pure `viewerCommandPolicy(command)`; `handleCommand` refuses non-allowlisted commands for viewers; `runManualCompact` and `startRun` refuse when a viewer (covers `/compact`, background completions, inbox wakes).
  - verify: new table-driven test + viewer IT test (`/compact` refusal text, zero owner bytes).
- [x] T6 Viewer compaction visibility (AC7/UT-3): `FileSessionEventSource` projects `compact_checkpoint` records as system rows (checkpoint id, parent, covered count) instead of dropping them.
  - verify: `dart test test/session/attach/attach_test.dart`.
- [x] T7 Bounded viewer reads (AC7/IT-6): event source uses `RangedReadFileSystem` byte-cursor incremental reads + tail-bounded initial backlog when the env supports it; whole-file fallback preserved for backends without ranged reads.
  - verify: gated-filesystem test — marathon history never fully re-read per poll.
- [x] T8 Loud fail-open (AC9/E5): `LeaseUnenforced` prints the persistent "ownership unconfirmed; another process may also drive" warning (interactive + headless).
  - verify: viewer test asserts the warning line.
- [x] T9 bootId request blobs (AC8/UT-4/IT-8): `TrajectoryRequestBlobStore(bootId: …)` → `<bootId>-<n>.json`; legacy numeric naming/reads preserved; wire `leaseBootId` from CLI + app.
  - verify: `dart test test/trajectory/trajectory_request_blobs_test.dart`.

## Decisions
- Vacuum at open stays pre-claim: it is opt-in config and already self-guards on a live presence row (another instance holds the session); moving it post-claim would break the warm-switch fingerprint ordering.
- E2E PTY suites and `fa session status` inspector are out of this leg's scope (named second-tier/follow-up); UT/IT coverage pinned instead.
- Default `bootId: null` keeps legacy `<n>.json` naming for existing tests/hosts — only wired sites emit `<bootId>-<n>.json`.

## Open questions
- None blocking; tty source is `TTY` env with `unknown` fallback (E12 default).
