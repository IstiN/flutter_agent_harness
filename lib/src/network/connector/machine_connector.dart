/// The composition root of the machine connector (contract
/// `docs/fa_network_connector.md` §10): wires registry + ACL + mux +
/// outbox + presence + upstream into one device-connector surface —
/// `start()`/`stop()`, `sendMail(...)`, `registerLocalSink(...)`, inbound
/// mail → ACL → sink write → ack only after the sink confirms, and the
/// presence publisher pulling registry + lease state via delegates.
///
/// Data flow (§3–§6):
/// - inbound: upstream frames → mux demux (msgId dedup, route by
///   `(network, channel, to)`) → ACL sanitize → local sink write →
///   `acknowledge` AFTER the sink completes (§3 ack-after-write); a
///   throwing sink is NOT acked so the server redelivers (no lost input);
///   an ACL rejection is reported AND acked (no redelivery loop of
///   refused payloads); unrouted mail is answered with an `error` frame
///   referencing the mail's msgId; own-reply-echo-shaped frames (sender
///   equals the addressed agent, empty payload — `DecodedMail.ownEcho`)
///   are acked either way, but split by frame id: our minted id = quiet
///   echo drop, anything else = malformed inbound with a rewritten
///   sender, acked with a loud ::warning + AC6 rejection (incident
///   8ff48b96 belt);
/// - outbound: `sendMail` mints the msgId ONCE (it IS the fanet1 frameId
///   — contract v1.1), puts it in the outbox and drains head-first while
///   the upstream is ready; a failed/lost link leaves the frame queued
///   and the reconnect re-kicks the drain — order intact, ids stable
///   (AC5);
/// - presence: the engine emits frames on flips + heartbeat; delegates
///   pull exposure (device registry) and owner leases (lease store);
///   registry toggles trigger an immediate republish (§6: within one
///   heartbeat).
///
/// Pure Dart: no `dart:io`, no Flutter.
library;

import 'dart:async';
import 'dart:collection';

import 'connector_mux.dart';
import 'device_dm.dart' show dmTraceAddressPrefix;
import 'device_registry.dart';
import 'dm_trace.dart';
import 'envelope.dart';
import 'exposure_acl.dart';
import 'offline_outbox.dart';
import 'presence_engine.dart';
import 'upstream_client.dart';

/// Decodes one inbound mail frame to the plain text the ACL and the sink
/// see. The default ([plainCiphertextDecoder]) treats the ciphertext as
/// plain text (personal-network/dev mode); the fanet1 device-DM codec plugs
/// into this seam and returns authenticated metadata with the full payload.
typedef MailDecoder = FutureOr<DecodedMail> Function(NetworkEnvelope envelope);

/// The complete decrypted mail payload and its optional DM routing metadata.
///
/// [payload] deliberately retains a structured DM wrapper: the connector ACL
/// must inspect the complete decrypted value, not only an extracted `text`
/// field. DM senders use [sessionId] and [senderPubkey] to construct durable
/// reply routes; [threaded] preserves the app's legacy-raw-reply contract.
final class DecodedMail {
  const DecodedMail({
    required this.payload,
    this.sessionId,
    this.senderPubkey,
    this.threaded = false,
    this.ownEcho = false,
  });

  /// Complete decrypted payload (or the opaque plaintext in pass-through
  /// mode). This is the value the remote-write ACL sanitizes.
  final String payload;

  /// Target session carried inside an encrypted DM wrapper, when present.
  final String? sessionId;

  /// Base64 X25519 sender public key from an authenticated fanet1 frame.
  final String? senderPubkey;

  /// Whether the sender opted into structured/threaded DM replies.
  final bool threaded;

  /// Decoder classification: this frame has the own-reply-echo SHAPE — the
  /// envelope sender equals the addressed local agent, so the codec cannot
  /// decrypt it (our own replies are sealed to the user) and returned an
  /// empty payload. The connector belt classifies by frame id: an id THIS
  /// connector minted is a benign echoed reply (quiet ack/drop); any other
  /// id is a malformed inbound whose sender was rewritten — acknowledged
  /// (no redelivery loop) but never silently (incident 8ff48b96: a user DM
  /// relayed with `from` rewritten to the addressee was ACL-rejected as an
  /// empty write and lost).
  final bool ownEcho;
}

/// A permanent, credential-free inbound mail decode rejection.
///
/// Hosts ack these failures to prevent malicious or undecryptable payloads
/// from redelivering forever. Key-store and other transient failures MUST NOT
/// be converted to this type. [reason] never contains plaintext or keys.
final class MailDecodeException implements Exception {
  const MailDecodeException(this.reason);

  /// Stable safe-to-log rejection reason.
  final String reason;

  @override
  String toString() => 'MailDecodeException: $reason';
}

/// The plain-ciphertext pass-through decoder.
DecodedMail plainCiphertextDecoder(NetworkEnvelope envelope) =>
    DecodedMail(payload: envelope.ciphertext ?? '');

/// Pulls the session ids with an ACTIVE owner lease (§5, issue #428
/// semantics). Polled by the presence publisher at start, upstream attach
/// and registry changes.
typedef SessionLeaseDelegate = Future<Set<String>> Function();

/// One accepted inbound mail handed to a local sink: the original frame
/// plus the ACL-sanitized plain user text (remote writers are viewers —
/// §6).
final class InboundMail {
  const InboundMail({
    required this.envelope,
    required this.text,
    this.sessionId,
    this.senderPubkey,
    this.threaded = false,
  });

  /// The wire frame (msgId/network/channel/from/to as received).
  final NetworkEnvelope envelope;

  /// The plain user text after connector-side sanitization.
  final String text;

  /// Target session from the authenticated DM wrapper, when present.
  final String? sessionId;

  /// Base64 X25519 sender public key from the authenticated fanet1 frame.
  final String? senderPubkey;

  /// Whether replies should retain the structured DM thread wrapper.
  final bool threaded;

  /// The frame id (dedup/ack key).
  String get msgId => envelope.msgId;

  @override
  String toString() => 'InboundMail($msgId text:<${text.length} chars>)';
}

/// One ACL-refused remote write (§6 AC6 reporting).
final class RejectedMail {
  const RejectedMail({required this.envelope, required this.reason});

  /// The refused frame.
  final NetworkEnvelope envelope;

  /// The connector-side refusal reason (server checks are structural
  /// only — content sanitization is connector-only per amendment v1.1).
  final String reason;

  @override
  String toString() => 'RejectedMail(${envelope.msgId}: $reason)';
}

/// The machine connector composition root.
final class MachineConnector {
  /// Builds a connector. [registry] and [upstream] are required; the mux,
  /// outbox and presence engine default to fresh instances. [decodeMail]
  /// defaults to the plain-ciphertext pass-through; [leases] polls the
  /// owner-lease store; [liveLeasesSync] overrides the lease view with a
  /// sync delegate when a host prefers push updates.
  MachineConnector({
    required this.registry,
    required this.upstream,
    ConnectorMux? mux,
    OutboxStore? outbox,
    PresenceEngine? presence,
    this.decodeMail = plainCiphertextDecoder,
    this.leases,
    this._liveLeasesSync,
    this.idFactory = defaultIdFactory,
    this.traceSide,
    void Function(String)? onLog,
  }) : mux =
           mux ??
           ConnectorMux(
             onUnrouted: (envelope) => onLog?.call(
               'unrouted mail (${envelope.msgId}) on '
               '${envelope.network}/${envelope.channel}',
             ),
             onInvalid: (envelope, problems) => onLog?.call(
               'invalid frame dropped (${envelope.msgId}): '
               '${problems.join('; ')}',
             ),
           ),
       outbox = outbox ?? MemoryOutboxStore(),
       presence = presence ?? PresenceEngine(idFactory: idFactory),
       _onLog = onLog {
    // The composition owns the presence pull: exposure from the registry,
    // leases from the (cached) async delegate.
    this.presence.exposedSessions = _exposedSessionIds;
    this.presence.liveLeases = () => _leaseCache;
    // Presence agents must carry dmPub: without it a presence write made
    // the server REPLACE the agent row keyless, wiping the roster-PATCH
    // key and breaking every phone DM with 'no roster dmPub' (2026-12-07).
    this.presence.dmPubFor = registry.dmPubOf;
  }

  /// The local exposure registry (§2/§6).
  final DeviceRegistry registry;

  /// The upstream device socket client (§4).
  final ConnectorUpstreamClient upstream;

  /// The envelope mux (§3 demux/dedup/ordering).
  final ConnectorMux mux;

  /// The offline outbox (§4/§10): frames minted while disconnected.
  final OutboxStore outbox;

  /// The presence engine (§5).
  final PresenceEngine presence;

  /// Inbound mail decoder seam (DM fanet1 rides a later slice, §7).
  final MailDecoder decodeMail;

  /// Owner-lease poll (§5): session ids with an active lease.
  final SessionLeaseDelegate? leases;

  /// Frame id factory.
  final IdFactory idFactory;

  final void Function(String)? _onLog;

  /// The component's `[dm-trace]` formatter (docs/dm-tracing.md): one
  /// instance, every DM hop line of this file goes through it.
  final _trace = DmTrace();

  /// The `side=` label of every trace line (docs/dm-tracing.md joins the
  /// three logs on it): the daemon host passes `daemon`, the CLI session's
  /// own presence `cli`, the app `app`. Null = `daemon`.
  final String? traceSide;
  final Set<String> Function()? _liveLeasesSync;
  var _leaseCache = const <String>{};
  StreamSubscription<NetworkEnvelope>? _inboundSubscription;
  StreamSubscription<ConnectorLinkState>? _stateSubscription;
  StreamSubscription<PresenceFrame>? _presenceSubscription;
  StreamSubscription<DeviceRegistryChange>? _registrySubscription;
  bool _draining = false;
  bool _started = false;

  final _rejections = StreamController<RejectedMail>.broadcast();
  final _rosterFrames = StreamController<NetworkEnvelope>.broadcast();
  final _presenceFrames = StreamController<NetworkEnvelope>.broadcast();
  final _wakeHints = StreamController<NetworkEnvelope>.broadcast();
  final _dmMail = StreamController<InboundMail>.broadcast(sync: true);

  /// ACL-refused remote writes (AC6 reporting).
  Stream<RejectedMail> get rejections => _rejections.stream;

  /// Roster snapshots/patches from the server (§4).
  Stream<NetworkEnvelope> get rosterFrames => _rosterFrames.stream;

  /// Presence frames from the server (network-wide presence view).
  Stream<NetworkEnvelope> get presenceFrames => _presenceFrames.stream;

  /// Wake hints (§8; mobile/extension wake rides a later slice).
  Stream<NetworkEnvelope> get wakeHints => _wakeHints.stream;

  /// Post-sink observation of accepted inbound mail.
  ///
  /// This is NOT a delivery mechanism: the owning [registerLocalSink] future
  /// has already completed when an event is emitted, and the connector acks
  /// immediately afterwards. Listeners must never be responsible for mailbox
  /// writes or delivery backpressure.
  Stream<InboundMail> get dmMail => _dmMail.stream;

  /// Whether the upstream link is ready (handshake complete).
  bool get isConnected => upstream.isReady;

  /// Whether [start] is active.
  bool get isRunning => _started;

  /// Frames still queued in the offline outbox (AC5 assertion seam).
  Future<int> pendingMailCount() => outbox.pendingCount();

  /// Starts everything: upstream connect loop, presence heartbeat, frame
  /// wiring and the outbox drain. Idempotent.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    await _refreshLeases();
    _registrySubscription = registry.changes.listen((_) {
      presence.publishNow();
      unawaited(_refreshLeases());
    });
    _presenceSubscription = presence.frames.listen(
      (frame) => unawaited(_publishPresence(frame)),
    );
    _inboundSubscription = upstream.inbound.listen(_handleFrame);
    _stateSubscription = upstream.stateChanges.listen((state) {
      switch (state) {
        case ConnectorLinkState.connected:
          presence.markConnected();
          unawaited(_refreshLeases());
          unawaited(_drainOutbox());
        case ConnectorLinkState.disconnected:
          presence.markSocketLost();
        case ConnectorLinkState.connecting:
        case ConnectorLinkState.handshaking:
          break;
      }
    });
    await upstream.start();
    presence.start();
  }

  /// Clean stop: the machine deregisters immediately server-side (§5).
  /// Idempotent.
  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    await _inboundSubscription?.cancel();
    await _stateSubscription?.cancel();
    await _presenceSubscription?.cancel();
    await _registrySubscription?.cancel();
    _inboundSubscription = null;
    _stateSubscription = null;
    _presenceSubscription = null;
    _registrySubscription = null;
    presence.stop();
    await upstream.stop();
  }

  /// Queues one outbound mail frame and drains while the link is up.
  /// [ciphertext] is the opaque fanet1 frame (§7); the minted [msgId] is
  /// returned and is REUSED byte-for-byte on every retry (contract v1.1 —
  /// the id is the frameId/HKDF salt/AAD/dedup key).
  Future<String> sendMail({
    required String network,
    required String channel,
    required String from,
    String? to,
    String? ciphertext,
    FutureOr<String> Function(String frameId)? ciphertextFor,
  }) async {
    if ((ciphertext == null) == (ciphertextFor == null)) {
      throw ArgumentError('provide exactly one of ciphertext or ciphertextFor');
    }
    final msgId = idFactory();
    // Echo-dedup state: the id is recorded at mint time so the inbound
    // belt can distinguish our own fanned-back replies (quiet ack/drop)
    // from a foreign frame whose sender was rewritten (loud, incident
    // 8ff48b96). An echo can only exist after the server saw the frame,
    // so recording before the drain is safe.
    _rememberSentMail(msgId);
    final body = ciphertext ?? await ciphertextFor!(msgId);
    final envelope = NetworkEnvelope(
      kind: NetworkEnvelopeKind.mail,
      msgId: msgId,
      network: network,
      channel: channel,
      from: from,
      to: to,
      ts: rfc3339Timestamp(DateTime.now().toUtc()),
      ciphertext: body,
    )..requireValid();
    await outbox.put(OutboxEntry(envelope: envelope));
    if (!upstream.isReady) {
      // The frame waits in the outbox for the next connect (AC5) — the
      // trace names the wait so a "sent" reply that never left the machine
      // is attributable.
      _traceCall(DmHop.outboxEnqueue, envelope.msgId, const {
        'reason': 'upstream_down',
      });
    }
    unawaited(_drainOutbox());
    return envelope.msgId;
  }

  /// Recently minted outbound mail ids — the own-echo half of the belt.
  /// Bounded like the mux dedup window; per-process by design (a fresh
  /// incarnation re-learns nothing, so an old own echo re-classifies as
  /// non-echo: still acked, the warning is the honest signal).
  final _sentMailIds = <String>{};
  final _sentMailOrder = Queue<String>();

  void _rememberSentMail(String msgId) {
    if (!_sentMailIds.add(msgId)) return;
    _sentMailOrder.addLast(msgId);
    while (_sentMailOrder.length > ConnectorMux.defaultDedupWindow) {
      _sentMailIds.remove(_sentMailOrder.removeFirst());
    }
  }

  /// Registers a local sink for `(network, channel, to)` mail: the write
  /// is ACL-sanitized plain user text (§6); the connector acks ONLY after
  /// [sink] completes — a throw means no ack, and the server redelivers
  /// (§3/§4: no lost input).
  SinkRegistration registerLocalSink({
    required String network,
    required String channel,
    String? to,
    required Future<void> Function(InboundMail mail) sink,
  }) => mux.registerSink(
    MailRoute(network: network, channel: channel, to: to ?? ''),
    (envelope) => _deliverToSink(envelope, sink),
  );

  Future<void> _deliverToSink(
    NetworkEnvelope envelope,
    Future<void> Function(InboundMail mail) sink,
  ) async {
    // DM echoes are identified by the exact id minted for OUR outbound
    // frame, before direction/shape decoding. The server rewrites every
    // authenticated sender to the account uid, so a same-account CLI reply
    // can legitimately arrive as from == to == user:<uid> with a FOREIGN
    // id; that reply must continue through user-side decryption instead of
    // being mistaken for this connector's echo.
    if (isDmChannel(envelope.channel ?? '') &&
        _sentMailIds.contains(envelope.msgId)) {
      _traceCall(DmHop.echoDrop, envelope.msgId, const {'reason': 'own_echo'});
      _onLog?.call(
        'own reply echo (own DM echo) acknowledged and dropped '
        '(${envelope.msgId})',
      );
      _acknowledge(envelope.msgId);
      return;
    }

    final DecodedMail decoded;
    try {
      decoded = await decodeMail(envelope);
    } on MailDecodeException catch (error) {
      _rejections.add(RejectedMail(envelope: envelope, reason: error.reason));
      _traceCall(DmHop.aclDrop, envelope.msgId, {'reason': error.reason});
      _onLog?.call(
        'permanently rejected undecryptable mail ${envelope.msgId}: '
        '${error.reason}',
      );
      // A permanent cryptographic/shape failure must not redeliver forever.
      _acknowledge(envelope.msgId);
      return;
    } on Object catch (error) {
      // Secure-store and other transient decode failures leave the original
      // unacked. Never log the thrown value: host errors may contain secrets
      // — the runtime TYPE is safe and is what a field diagnosis needs.
      _onLog?.call(
        'mail decode failed for ${envelope.msgId} (${error.runtimeType}); '
        'delivery left unacked, redelivery will retry',
      );
      // gh-2570: the retry must not demux as a duplicate.
      mux.release(envelope.msgId);
      return;
    }

    if (decoded.ownEcho && decoded.payload.isEmpty) {
      // Own-reply-echo belt (incident 8ff48b96): the decoder flagged the
      // echo SHAPE — envelope sender equals the addressed local agent, so
      // the payload is empty by construction. The frame id is the only
      // honest classifier left: an id this connector minted is our own
      // fanned-back reply (quiet ack/drop); anything else is a malformed
      // inbound whose sender was rewritten somewhere on the wire. Both
      // ack — the server caps redelivery (32/device) — but the rewrite
      // case is NEVER silent: the ::warning log line plus the AC6
      // rejection surface make a recurrence visible in the field.
      if (_sentMailIds.contains(envelope.msgId)) {
        _traceCall(DmHop.echoDrop, envelope.msgId, const {
          'reason': 'own_echo',
        });
        _onLog?.call(
          'own reply echo acknowledged and dropped (${envelope.msgId})',
        );
      } else {
        const reason =
            'non-echo frame with rewritten sender: sender id equals the '
            'addressed agent and the payload is empty';
        _rejections.add(RejectedMail(envelope: envelope, reason: reason));
        _traceCall(DmHop.aclDrop, envelope.msgId, const {
          'reason': 'rewritten_sender',
        });
        _onLog?.call(
          '::warning non-echo frame with rewritten sender '
          '(${envelope.msgId}): sender id equals the addressed agent with '
          'an empty payload; acknowledged as malformed inbound '
          '(incident 8ff48b96 shape)',
        );
      }
      _acknowledge(envelope.msgId);
      return;
    }

    // ACL inspection always sees the COMPLETE decrypted wrapper. Its allow
    // result is the only plain text a local sink can observe.
    final decision = sanitizeRemoteWrite(decoded.payload);
    if (decision is AclReject) {
      _rejections.add(
        RejectedMail(envelope: envelope, reason: decision.reason),
      );
      _traceCall(DmHop.aclDrop, envelope.msgId, {'reason': decision.reason});
      _onLog?.call('ACL rejected mail ${envelope.msgId}: ${decision.reason}');
      // Acked: refused content must not loop via redelivery (§6 AC6).
      _acknowledge(envelope.msgId);
      return;
    }
    final mail = InboundMail(
      envelope: envelope,
      text: (decision as AclAllow).text,
      sessionId: decoded.sessionId,
      senderPubkey: decoded.senderPubkey,
      threaded: decoded.threaded,
    );
    try {
      await sink(mail);
    } on Object catch (error) {
      // No ack — the server redelivers (§3: no lost input); gh-2570: the
      // redelivery must be processed again, not dropped as a duplicate.
      _onLog?.call('sink write failed for ${envelope.msgId}: $error');
      mux.release(envelope.msgId);
      return;
    }
    _dmMail.add(mail);
    _acknowledge(envelope.msgId);
  }

  /// [rfc3339Timestamp] at millisecond precision (no microsecond tail) —
  /// the stamp shape of the trace lines themselves.
  static String _traceIso(DateTime time) {
    final iso = rfc3339Timestamp(time);
    final dot = iso.indexOf('.');
    return dot < 0 ? iso : '${iso.substring(0, dot + 4)}Z';
  }

  /// Emits one `[dm-trace]` line for [msgId] through the `onLog` seam,
  /// tagged with this component's [traceSide].
  void _traceCall(DmHop hop, String msgId, Map<String, Object?> fields) {
    _onLog?.call(
      _trace.line(
        hop,
        msgId: msgId,
        fields: {'side': traceSide ?? 'daemon', ...fields},
      ),
    );
  }

  /// Acks [msgId] upstream and names it: `ack_tx via=live` on a ready link,
  /// `via=deferred` while offline (the server redelivers; the connector
  /// acks then). Every ack path of the inbound belt goes through here so a
  /// `grep <msgId>` always shows whether the frame was acknowledged.
  void _acknowledge(String msgId) {
    // gh-2570: publish the terminal state BEFORE the first ack write —
    // a duplicate in a later event-loop turn can then only RE-ack
    // (idempotent), never ack an in-flight frame early. The mux reports
    // the id as ackable from this point until it is released or evicted.
    mux.markAckable(msgId);
    _traceCall(DmHop.ackTx, msgId, {
      'via': upstream.isReady ? 'live' : 'deferred',
    });
    upstream.acknowledge(msgId);
  }

  /// The `dedup_drop` branch for one collapsed duplicate (gh-2570): the
  /// remembered completion state decides whether the duplicate repairs a
  /// lost ack (ackable), stays coalesced and unacked (in flight), or is a
  /// same-id content conflict that never inherits the original's ack.
  void _traceDuplicate(NetworkEnvelope envelope) {
    final firstSeen = mux.firstSeenAt(envelope.msgId);
    final firstSeenField = firstSeen == null ? null : _traceIso(firstSeen);
    if (mux.conflictsWithRemembered(envelope)) {
      // E6: the id is reused with a different route/ciphertext — not a
      // benign duplicate. Never ack from the original's terminal state;
      // surface a credential-free warning (msgId only, no content).
      _traceCall(DmHop.dedupDrop, envelope.msgId, {
        'reason': 'id_conflict',
        'firstSeen': firstSeenField,
      });
      _onLog?.call(
        '::warning mail ${envelope.msgId} reuses an in-window dedup id '
        'with a different route/ciphertext; dropped unacked (no ack '
        'inherited from the original id state)',
      );
      return;
    }
    final ackable = mux.isAckable(envelope.msgId);
    _traceCall(DmHop.dedupDrop, envelope.msgId, {
      'state': ackable ? 'ackable' : 'in_flight',
      'firstSeen': firstSeenField,
    });
    if (!ackable) return;
    // AC1: the original reached an ack-worthy terminal state but its ack
    // may have been lost (offline drop, failed write). Relay acks are
    // idempotent — the replacement ack stops the redelivery loop without
    // a second decode/ACL/sink execution.
    _acknowledge(envelope.msgId);
  }

  void _handleFrame(NetworkEnvelope envelope) {
    switch (envelope.kind) {
      case NetworkEnvelopeKind.mail:
        _handleMail(envelope);
      case NetworkEnvelopeKind.roster:
        _rosterFrames.add(envelope);
      case NetworkEnvelopeKind.presence:
        _presenceFrames.add(envelope);
      case NetworkEnvelopeKind.wakeHint:
        _wakeHints.add(envelope);
      case NetworkEnvelopeKind.error:
        _onLog?.call(
          'server error for ${envelope.refId ?? '?'}: '
          '${envelope.payload['message'] ?? ''}',
        );
      case NetworkEnvelopeKind.ack:
      case NetworkEnvelopeKind.hello:
      case NetworkEnvelopeKind.helloOk:
      case NetworkEnvelopeKind.ping:
      case NetworkEnvelopeKind.pong:
        break;
    }
  }

  /// Demuxes one inbound mail frame; unrouted addresses are refused by
  /// an error frame referencing the mail (§3) so the server stops
  /// redelivering payloads no local sink owns.
  void _handleMail(NetworkEnvelope envelope) {
    // The first hop of every inbound DM (docs/dm-tracing.md): envelope
    // metadata only — the sender's device prefix and the frame kind (the
    // session id lives inside the ciphertext and surfaces at inbox_write).
    _traceCall(DmHop.frameRx, envelope.msgId, {
      'from': dmTraceAddressPrefix(envelope.from ?? ''),
      'kind': envelope.kind.wireName,
    });
    final outcome = mux.demux(envelope);
    if (outcome == DemuxOutcome.duplicate) {
      _traceDuplicate(envelope);
    }
    if (outcome != DemuxOutcome.unrouted) return;
    unawaited(
      upstream
          .send(
            NetworkEnvelope(
              kind: NetworkEnvelopeKind.error,
              msgId: idFactory(),
              refId: envelope.msgId,
              ts: rfc3339Timestamp(DateTime.now().toUtc()),
              payload: {
                'message':
                    'no local sink for ${envelope.to ?? envelope.channel}',
              },
            ),
          )
          .catchError((Object _) {}),
    );
  }

  Future<void> _publishPresence(PresenceFrame frame) async {
    try {
      await upstream.send(frame.toEnvelope(idFactory: idFactory));
    } on ConnectorOfflineException {
      // Presence is periodic — the next heartbeat carries it (§5).
    } on Object catch (error) {
      _onLog?.call('presence publish failed: $error');
    }
  }

  /// Drains the outbox head-first while the link is up (AC5) and names
  /// the attempt when there was something to drain: the `outbox_drain`
  /// line (`queued`, the head's `ageMs`, `delivered`) — `reason` appears
  /// when the send failed and the head stayed queued for the next connect.
  Future<void> _drainOutbox() async {
    if (_draining) return;
    _draining = true;
    try {
      final pending = upstream.isReady ? await outbox.list() : const [];
      if (pending.isEmpty) return;
      final head = pending.first;
      Object? failure;
      final delivered = await drainOutbox(outbox, (entry) async {
        try {
          await upstream.send(entry.envelope);
        } on Object catch (error) {
          failure = error;
          rethrow;
        }
      }, canSend: () => upstream.isReady);
      _traceCall(DmHop.outboxDrain, head.envelope.msgId, {
        'queued': pending.length,
        'ageMs': _trace.ageMs(head.queuedAt),
        'delivered': delivered,
        if (delivered == 0)
          'reason': failure == null || failure is ConnectorOfflineException
              ? 'upstream_down'
              : 'send_failed',
      });
    } finally {
      _draining = false;
    }
  }

  Future<void> _refreshLeases() async {
    if (_liveLeasesSync != null) {
      _leaseCache = _liveLeasesSync();
      return;
    }
    final delegate = leases;
    if (delegate == null) return;
    try {
      _leaseCache = await delegate();
    } on Object catch (error) {
      _onLog?.call('lease refresh failed: $error');
    }
  }

  /// Exposed session ids across every configured network — the presence
  /// frame's session surface (§5/§6, exposed entries only).
  Set<String> _exposedSessionIds() {
    final ids = <String>{};
    for (final network in registry.networkIds) {
      for (final agent in registry.rosterProjection(network).agents) {
        ids.addAll(agent.sessions);
      }
    }
    return ids;
  }

  /// Closes the connector's streams (after [stop]).
  void dispose() {
    _rejections.close();
    _rosterFrames.close();
    _presenceFrames.close();
    _wakeHints.close();
    _dmMail.close();
    mux.dispose();
  }
}
