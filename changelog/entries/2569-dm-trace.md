---
type: feat
scope: network
---

- feat(network,app): `[dm-trace]` end-to-end Device-DM tracing (docs/dm-tracing.md) —
  one line per hop keyed by `msgId` with `side=daemon|cli|app`: daemon/CLI
  `frame_rx`, `dedup_drop`, `echo_drop`, `acl_drop`, `inbox_write`, `ack_tx`,
  `inbox_pickup`, `run_deliver`, `wake_launch`, `send_rpc`, `frame_tx`
  (`kind`/`bytes`/`helloBytes`), `outbox_enqueue`/`outbox_drain`, `ack_rx`,
  `upstream_open` (reason `daemon_start|one_shot_fallback`), `upstream_close`
  (`code reason who durationMs` — `ConnectorCloseInfo.closeReason` is now
  forwarded), `roster_publish` (`seq sessions agents fp`); app `send`,
  `status` (`queued|accepted`, `ageMs`, `correlated`), lifecycle-aware
  `upstream_close` (`who=client|server|upstream`, `src=lifecycle`). The
  connector daemon used to pass NO `onLog` — every diagnostic was discarded;
  it now appends to `~/.fah/logs/connector.log` (bin/fah_connector_log.dart,
  `FA_CONNECTOR_STDERR_LOGS=1` mirrors). No behaviour change. First run
  found the 2026-12-01 socket storm (oversized presence frame vs the relay's
  32 KiB read limit, fixed server-side) and six client follow-ups listed in
  the doc (duplicate drops never acked, in-memory daemon outbox, 15 s
  deliver-ack redelivery latency, no client payload budget, send_rpc timeout
  mismatch, full-snapshot roster churn).
