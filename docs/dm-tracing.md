# DM tracing — end-to-end `[dm-trace]` log lines

Every Device-DM frame carries a `msgId`. This document pins the hop table:
the one log line each hop emits, so `grep <msgId>` across the three logs
(CLI daemon, Flutter app, fa_network relay) yields the full timeline of one
message and every latency gap / drop / duplicate is attributable to a named
hop.

Incidents that motivated it (2026-11-17, 2026-11-29, 2026-12-01): inbound DMs
landing 1–10 min late with no local trace, replies reported "queued" by the
tool but never seen on the phone, sockets closing every ~5 min with no code,
roster order jumps and duplicate rows. The first run of this trace found the
2026-12-01 storm root cause (see §Findings).

## Line format

```
[dm-trace] <ISO-8601 UTC, ms> hop=<hop> msgId=<msgId> side=<side> k=v k=v
```

- `side` = `daemon` (the per-machine connector daemon, `fa connector run`),
  `cli` (a CLI session's fallback presence / inbox probe), `app` (Flutter
  app), `relay` (fa_network — its lines use `ev=<event>` instead of hop
  names; see §Server side). Hop names are the closed `DmHop` enum in
  `lib/src/network/connector/dm_trace.dart` (`DmTrace.line`, pure Dart).
- Emitted through the existing `onLog` seam of the connector stack
  (`MachineConnector`, `UpstreamClient`, `MultiSessionConnectorHost`,
  `DeviceConnectorService`); each component gets its `side` from the
  `traceSide` ctor param. No second logger, no behaviour change.
- No payload text, key material or tokens. `msgId` plus routing metadata
  only (device/address prefixes, session ids, counts, codes, ages).
- Where it lands: daemon → `~/.fah/logs/connector.log` (append-only via
  `bin/fah_connector_log.dart`; `FA_CONNECTOR_STDERR_LOGS=1` mirrors to
  stderr; non-trace lines get an ISO-ms stamp, trace lines are verbatim).
  Before this PR the daemon passed **no** `onLog` and discarded every
  diagnostic. CLI session side → `~/.fah/logs/fa.log` through the existing
  `_logDiagnostic` seam. App → the existing app log.

## Hop table — CLI daemon / session

| hop               | emitted at                                             | fields |
|-------------------|--------------------------------------------------------|--------|
| `frame_rx`        | `machine_connector.dart` `_handleMail` entry           | `from=<8-char sender prefix>` `kind` |
| `dedup_drop`      | duplicate msgId branch (`_traceDuplicate`, gh-2570)     | `state=ackable\|in_flight` (benign duplicate) or `reason=id_conflict` (re-used id, different route/ciphertext), plus `firstSeen=<ISO>`; an `ackable` duplicate is followed by a replacement `ack_tx` |
| `echo_drop`       | own-echo / rewritten-sender branch                      | `reason=own_echo\|rewritten_sender` |
| `acl_drop`        | undecryptable / ACL reject                              | `reason` (detailed ACL line kept) |
| `inbox_write`     | host sink, after the session inbox file is written      | `session` |
| `ack_tx`          | after `upstream.acknowledge`                            | `via=live\|deferred` |
| `inbox_pickup`    | `agent_cli_inbox.dart` idle probe reads the mail        | `ageMs` (since the mail's `ts`) |
| `run_deliver`     | mail enqueued into the session run                      | `ageMs` |
| `wake_launch`     | host wake launcher for a sleeping session               | `target` `rc` `reason` |
| `send_rpc`        | daemon side (msgId minted) and session side (msgId back)| `addr=<12-char route prefix>` `session` `ms` |
| `frame_tx`        | `upstream_client.dart` socket send ok                   | `kind=mail\|ack\|hello\|presence` `bytes` `linkAgeMs` (+`ref=` for acks, `sessions=` for hello/presence) |
| `outbox_enqueue`  | `sendMail` while the link is down                       | `reason=upstream_down` |
| `outbox_drain`    | composition root (`machine_connector.dart`) on resume   | `queued` `ageMs` |
| `ack_rx`          | relay `ack` frame received                              | `msgId=<refId>` `rttMs` |
| `upstream_open`   | handshake ok                                            | `attempt` `afterMs` `backoffMs` `helloBytes` `reason=daemon_start\|one_shot_fallback` |
| `upstream_close`  | link lost / closed (once per link)                      | `code` `reason` `who=server\|client` `durationMs` |
| `roster_publish`  | roster PATCH accepted (`roster_patch_limiter.dart`)     | `seq` `sessions` `agents` `fp` |

The session id lives inside the ciphertext, so `frame_rx` cannot carry it;
it surfaces at `inbox_write` / `send_rpc`. The catalog size travels on
`frame_tx kind=hello|presence sessions=<n> bytes=<wire size>`, not on
`upstream_open`. `upstream_close` is emitted once per link (onError→onDone
report the same drop).

## Hop table — Flutter app (`flutter_app/lib/network/device_connector_service.dart`)

The SDK lines above reach the app log with `side=app` (the service passes
`traceSide: 'app'`). App-specific lines:

| hop              | where                                                | fields |
|------------------|------------------------------------------------------|--------|
| `send`           | `sendDmToAgent`, where the connector mints the msgId  | `addr=<agent>@<device 8-char prefix>` `session` |
| `status`         | `ChannelState.add` → `notifyDmReceipts` → `traceDmStatus` (model level, never in build) | `status=queued\|accepted` `ageMs` `receipt=queued\|accepted` (+`correlated=0` when the receipt's sessionId ≠ the row's — the clock stays) |
| `roster_publish` | after each merged REST PATCH                           | `seq` `sessions` `agents` `batches` `patched` `retract` |
| `upstream_close` | `connector_close_trace.dart` transport decorator (lifecycle-aware, in addition to the SDK line) | `src=lifecycle` `who=client\|server\|upstream` `code` `reason` `durationMs` `attempt` `lifecycle` |

`who` on the app side: `client` = the stack called `close()` or the app was
paused/hidden/detached (`reason=backgrounded lifecycle=paused`); `server` =
a close frame arrived (`code` present); `upstream` = no close frame in a
foreground app (`reason=no_close_frame` — dart:io leaves `closeCode` null,
which is exactly the old `link lost: socket closed` with no code).

`ack_rx` is not emitted by the app: the protocol has no relay→sender ack
frame; the sender's confirmation is its own echo, classified as
`echo_drop reason=own_echo` + `ack_tx`. The phone's pending clock clears
only when the peer CLI's `accepted` receipt lands with `replyTo == msgId`
and the same sessionId (`status=accepted`).

## Server side (fa_network repo — deployed 0e558a3/03a2754)

`[dm-trace] <ts> hop=relay msgId=<id> ev=<event> k=v` with events:
`dm-in` (hub-WS inbound), `dm-send` (HTTP send), `dm-dup` (id-dedup retry),
`dm-push` (handed to a live socket), `dm-box` (queued for resume),
`dm-shed` (mailbox overflow), `dm-resume` (unacked backlog on hello, `ids=`
csv), `dm-ack` (ack from a device), `socket-close` (`code reason
who=client|server|upstream durMs`). Ciphertext is never logged.

## Grep recipe

```sh
grep <msgId> ~/.fah/logs/connector.log ~/.fah/logs/fa.log
# phone: app log (yoloit_clip export), grep <msgId>
# server: fa_network relay log, grep <msgId>
grep 'hop=upstream_close' ~/.fah/logs/connector.log   # who closed, code, duration
grep 'hop=upstream_open.*helloBytes' ~/.fah/logs/connector.log   # frame sizes
```

Expected healthy timeline: `frame_rx` → `inbox_write` < 50 ms,
`inbox_pickup` ≤ probe interval, `run_deliver` at the next turn boundary;
outbound `send_rpc` → `frame_tx` < 100 ms on a live link, then the relay's
`dm-push` / `dm-ack`. Anything else is a named hop to look at.

## Findings from the first run (2026-12-01) — follow-ups, not fixed here

1. **Socket storm root cause (fixed server-side, fa_network 03a2754):** the
   client `presence` frame (catalog `sessionMetadata` for every session, sent
   on connect and on every heartbeat/poll) exceeded the relay's 32 KiB WS
   read limit → every dial died within ~500 ms → 1.2 s crash-loop, boxed
   mail, no acks. Server reads 512 KiB now. `hello` itself is small
   (deviceId + token). Client follow-up: trim the presence frame and enforce
   a wire budget — `maxEnvelopePayloadBytes` (256 KiB raw / ≈350 KB wire)
   exists in the contract but is enforced **nowhere in `lib/`**: an oversized
   mail is sent as-is, the relay kills the read, the outbox marks it sent.
2. **Duplicates (RESOLVED by gh-2570):** a redelivered duplicate of a
   terminally processed DM is now dropped (`dedup_drop`) **with** a
   replacement `ack_tx` (relay acks are idempotent), so a lost first ack no
   longer loops the relay to its cap. The `dedup_drop` line carries
   `state=ackable` (terminal duplicate → `ack_tx` follows) or
   `state=in_flight` (accepted but not terminal — coalesced, no ack; the
   original's completion decides), or `reason=id_conflict` (re-used id with
   a different route/ciphertext — dropped unacked, never inherits the
   original's ack). Signature: repeated `dedup_drop` with `state=in_flight`
   (or `reason=id_conflict`) and no `ack_tx` — `state=ackable` co-occurring
   with an `ack_tx` is the normal repair path, not a broken ack.
3. **Inbound latency:** the daemon waits 15 s for the CLI's `dm_deliver_ack`;
   on timeout the sink throws and the mail stays unacked until the relay
   redelivers. Sleeping sessions throw from the sink on purpose — the DM
   lands only on the redelivery after the wake. Signature: `frame_rx` → no
   `inbox_write` → `frame_rx` again → `inbox_write`; `wake_launch rc=`.
4. **Lost replies:** the daemon outbox defaults to `MemoryOutboxStore` —
   replies minted while the link is down are lost on daemon restart
   (`outbox_enqueue` with no later `frame_tx`).
5. **send_rpc mismatch:** the session→daemon RPC times out at 10 s; a slow
   daemon can mint the frame after the tool already reported an error.
6. **Roster churn:** a full snapshot is republished on every `connected`
   transition; `roster_publish seq/fp` makes redundant snapshots and
   refused PATCHes (seq gaps) visible.
