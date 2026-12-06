# gh-2570 plan — terminal-duplicate Device DM acknowledgement

One sentence: a redelivered Device DM whose original processing is complete
receives a replacement relay ack without being executed twice; in-flight or
transiently failed work is never acked early.

## Tasks

- [x] **T1 — mux terminal state (UT-1 core).** `ConnectorMux`: add bounded
  per-`msgId` completion state (`inFlight` set by `_remember`,
  `markAckable`/`isAckable` query; unknown id → non-ackable fail-safe),
  evicted/released with the id, cleared on dispose.
  - what: new enum + two maps (`_completion`, content fingerprint) + API
    `markAckable`, `isAckable`, `conflictsWithRemembered`.
  - verify: `dart test test/network/connector/connector_mux_test.dart` — new
    tests: terminal duplicate state, in-flight non-ackable, release clears,
    eviction clears, unknown id false, duplicate bursts bounded.

- [x] **T2 — id-content conflict detection (E6).** `ConnectorMux._remember`
  stores a SHA-256 fingerprint (network/channel/to/ciphertext — no from/ts:
  the relay rewrites senders and re-stamps) keyed by msgId;
  `conflictsWithRemembered(envelope)` compares fingerprints.
  - what: fingerprint map + query; `demux` behavior unchanged (duplicate
    stays `duplicate`, never executed twice).
  - verify: mux tests: same id same content → false; changed ciphertext →
    true; changed route → true; unknown id → false.

- [x] **T3 — replacement ack wiring (AC1/AC2/AC4).** `MachineConnector`:
  `_handleMail` duplicate branch — conflict → `dedup_drop reason=id_conflict`
  + credential-free `::warning`, never acked; benign ackable duplicate →
  `dedup_drop state=ackable` + `_acknowledge` (replacement, idempotent);
  in-flight duplicate → `dedup_drop state=in_flight`, no ack. `_acknowledge`
  marks `mux.markAckable` BEFORE the ack write (mark/ack ordering invariant).
  - verify: `machine_connector_test` — redelivery after successful write
    acks a second time (updates the old "no second ack" test to the new
    contract), in-flight duplicate does not ack, FIFO held.

- [x] **T4 — transient paths unchanged (AC3/#2636 preserved).** release paths
  (transient decode throw, sink throw) still call `mux.release` which now
  also clears completion+fingerprint; next delivery is fully fresh.
  - verify: existing #2636 regression tests pass unchanged; new test:
    duplicate → transient sink failure → no ack occurred → release → full
    reprocess → exactly one mailbox record.

- [x] **T5 — redaction byte-scan (AC7/E7).** All new traces carry only
  msgId/route prefixes/state/reason/firstSeen/ack outcome.
  - verify: extend the trace tests' payload/secret byte-scan to the new
    conflict warning line (attacker-controlled ciphertext never logged).

- [ ] **T6 — full regression + gates.**
  - verify: `dart test test/network/connector/` green; `dart analyze`;
    `dart format`; `dart test test/` full suite (background job).

## Decisions

- State lives in `ConnectorMux` (it owns the dedup window; completion is
  bounded by the same window and dies with the id — no second bookkeeping
  structure in the connector).
- `markAckable` inside `MachineConnector._acknowledge` — every ack-worthy
  terminal path already funnels through it; the mark-before-ack ordering
  invariant holds in one place.
- Fingerprint = `crypto` sha256 hex over `network\0channel\0to\0ciphertext`
  (direct dep already; 32 B/id × 4096 window = bounded; from/ts excluded —
  relay rewrites senders at persist time, incident 8ff48b96).
- Conflict duplicate still demuxes as `duplicate` (never executed) — the
  warning rides `dedup_drop reason=id_conflict` + `onLog ::warning`; no new
  DmHop (the hop set stays closed per docs/dm-tracing.md).
- Unrouted/invalid frames keep today's behavior (no ack, no state change) —
  not this card.

## Open questions

- None blocking. doc/dm-tracing.md Findings §2 describes the pre-fix bug as
  a historical field note ("follow-ups, not fixed here") — left untouched.
