# DM tracing — end-to-end `[dm-trace]` log lines

Every Device-DM frame carries a `msgId`. This document pins the hop table:
the one log line each hop MUST emit, so `grep <msgId>` across the three
logs (CLI daemon, Flutter app, fa_network relay) yields the full timeline
of one message and every latency gap / drop / duplicate is attributable
to a named hop.

Incidents that motivated it (2026-11-17, 2026-11-29, 2026-12-01): inbound
DMs landing 1–10 min late with no local trace, replies reported "queued"
by the tool but never seen on the phone, phone sockets closing every
~5 min, roster order jumps and duplicate rows.

## Line format (client side)

```
[dm-trace] <ISO-8601 UTC, ms> hop=<hop> msgId=<msgId> k=v k=v
```

- Emitted through the existing `onLog` seam of the connector stack
  (`MachineConnector`, `UpstreamClient`, `MultiSessionConnectorHost`,
  `DeviceConnectorService` on the app). Formatter:
  `lib/src/network/connector/dm_trace.dart` (`DmTrace.line`, pure Dart,
  unit-tested). Hop names are the `DmHop` enum — never free text.
- No payload text, no key material, no tokens. `msgId` plus routing
  metadata only (device id prefix, session id, counts, codes).
- Where it lands: CLI daemon → `~/.fah/logs/connector.log` (append-only,
  `bin/fah_connector.dart` wires `onLog` to it — today the daemon passes
  NO `onLog` and every diagnostic is discarded). App → the existing app
  log (`[devices]` stream). Relay → fa_network's `relay:` lines (owned
  by the fa_network repo, see §Server side).

## Hop table

### Inbound (phone → CLI session on a Mac)

| hop          | where (file)                                            | extra fields                                   |
|--------------|---------------------------------------------------------|------------------------------------------------|
| `frame_rx`   | `machine_connector.dart` `_handleMail` entry           | `from=<senderDevicePrefix> kind session`       |
| `dedup_drop` | `machine_connector.dart` duplicate-id branch            | `firstSeen=<ts>`                               |
| `echo_drop`  | `machine_connector.dart` own-echo branch                | `reason=own_echo`                              |
| `acl_drop`   | `machine_connector.dart` ACL reject                     | `reason=<...>` (existing)                      |
| `inbox_write`| `multi_session_connector_host.dart` sink (file write)   | `session path-depth`                           |
| `ack_tx`     | `machine_connector.dart` after `upstream.acknowledge`   | `via=live\|deferred`                           |
| `inbox_pickup`| `lib/src/cli/agent_cli_inbox.dart` probe reads the file| `ageMs=<now − sentAt>`                         |
| `run_deliver`| `lib/src/cli/agent_cli_network.dart` → `enqueueMessage`| `ageMs`                                        |
| `wake_launch`| `multi_session_connector_host.dart` wake launcher       | `target=<sessionName>` `rc`                    |

### Outbound (CLI session → phone)

| hop             | where                                                | extra fields                          |
|-----------------|------------------------------------------------------|---------------------------------------|
| `send_rpc`      | `connector_daemon_io.dart` `sendNetworkDmReply`      | `addr=<prefix>` `session`             |
| `frame_tx`      | `upstream_client.dart` socket send succeeds           | `bytes` `linkAgeMs`                   |
| `outbox_enqueue`| `connector_mux.dart` / `offline_outbox.dart`          | `reason=<upstream_down\|backoff>`      |
| `outbox_drain`  | `offline_outbox.dart` on resume                       | `queued=<n>` `ageMs`                  |
| `ack_rx`        | `upstream_client.dart` relay ack frame (if protocol)  | `rttMs`                               |

### Link + roster (both directions)

| hop              | where                          | extra fields                                   |
|------------------|--------------------------------|------------------------------------------------|
| `upstream_open`  | `upstream_client.dart`         | `attempt` `afterMs=<backoff>`                  |
| `upstream_close` | `upstream_client.dart`         | `code reason who=server\|client durationMs`    |
| `roster_publish` | host + app service             | `seq sessions=<n>` `sessions` fingerprint      |

### Flutter app (`flutter_app/lib/network/device_connector_service.dart`, DM chat)

`frame_tx`, `frame_rx`, `dedup_drop`, `echo_drop`, `ack_tx`, `ack_rx`,
`upstream_open`, `upstream_close` (with `code reason who durationMs`),
`status` (`pending→sent→delivered`, `ageMs` since send) and `send`
(`msgId`, `addr` prefix) — all through the service's existing `onLog`.

## Server side (fa_network repo — not this PR)

Requested from the fa_network agent: `relay: dm-in` / `dm-send` with
`msgId`, from-device prefix, `mode=pushed|boxed`, ack frames, boxing and
`device-mail-resume`, socket close `code` + `who` (server/client) +
`durationMs`. The client lines above join on `msgId`.

## Grep recipe

```sh
# one message across this machine
grep <msgId> ~/.fah/logs/connector.log ~/.fah/logs/fa.log
# phone: yoloit_clip → app log, grep <msgId>
# server: fa_network relay log, grep <msgId>
```

Expected healthy timeline: `frame_rx` → `inbox_write` < 50 ms,
`inbox_pickup` ≤ probe interval (seconds), `run_deliver` at the next
turn boundary; outbound `send_rpc` → `frame_tx` < 100 ms on a live link.
Anything else is a named hop to look at.
