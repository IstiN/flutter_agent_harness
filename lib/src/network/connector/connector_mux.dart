/// The envelope mux/demux of the machine connector (contract
/// `docs/fa_network_connector.md` §3): inbound mail routed by
/// `(network, channel, to)` to registered local sinks, `msgId` dedup with a
/// bounded window, per-route FIFO handler ordering that survives
/// reconnects, and an ordered outbound send queue.
///
/// Rules encoded from §3:
/// - the server routes mail by `(network, channel, to)` — the local demux
///   mirrors that keying exactly (AC2 isolation);
/// - at-least-once delivery upstream of the ack means duplicate `msgId`s
///   arrive after reconnects — the windowed dedup collapses them so sinks
///   see each mail once;
/// - per-sender order is preserved: handlers chain per route, the dedup
///   window is never reset on reconnect, and the outbound queue keeps
///   insertion order across attach/detach cycles.
///
/// Pure Dart: no `dart:io`, no Flutter.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'envelope.dart';

/// The routing key of one sink (contract §3): mail is demuxed by
/// `(network, channel, to)`. An empty [to] registers the CHANNEL catch-all
/// sink — it receives any mail on that channel when no exact-address sink
/// claimed it.
final class MailRoute {
  /// Registers a sink for [network]/[channel], optionally narrowed to one
  /// recipient address.
  const MailRoute({required this.network, required this.channel, this.to = ''});

  /// The network id.
  final String network;

  /// The channel id (group channel or `dm:...` virtual channel).
  final String channel;

  /// The exact recipient address (`<agent>@<device>` / `user:<id>`) or ''
  /// for the channel catch-all.
  final String to;

  @override
  bool operator ==(Object other) =>
      other is MailRoute &&
      other.network == network &&
      other.channel == channel &&
      other.to == to;

  @override
  int get hashCode => Object.hash(network, channel, to);

  @override
  String toString() =>
      'MailRoute($network/$channel${to.isEmpty ? '' : '/$to'})';
}

/// A local sink: the async handler one mail frame is written to. The mux
/// awaits the previous handler on the same route before invoking the next
/// one — per-route FIFO (contract §3 preserves per-sender order).
typedef MailSink = Future<void> Function(NetworkEnvelope envelope);

/// The ordered outbound sender attached via [ConnectorMux.attachOutbound].
typedef OutboundSender = Future<void> Function(NetworkEnvelope envelope);

/// What [ConnectorMux.demux] did with a frame.
enum DemuxOutcome {
  /// Matched a sink; the handler chain will run it (FIFO per route).
  delivered,

  /// The `msgId` was already seen inside the dedup window — collapsed.
  duplicate,

  /// No sink claims this `(network, channel, to)`; the frame was reported
  /// to the mux's `onUnrouted` hook.
  unrouted,

  /// The frame violates the §3 per-kind rules; reported to `onInvalid`.
  invalid,
}

/// The terminal completion state of one in-window `msgId` (gh-2570).
///
/// The dedup window alone only remembers "seen" — it cannot tell a
/// duplicate whether the original reached an ack-worthy terminal state.
/// This enum adds that bit:
///
/// - [inFlight]: accepted/queued but not terminal. A duplicate is
///   coalesced with the original and is NOT acked — the original's
///   completion decides the outcome (ack-after-write, contract §3).
/// - [ackable]: an ack-worthy terminal path completed (successful sink
///   write, permanent rejection, own echo). A duplicate keeps its
///   `dedup_drop` collapse and calls the relay ack again — relay acks are
///   idempotent, so a replacement ack repairs a lost first ack without a
///   second execution.
enum MailCompletion {
  /// Accepted/queued, no ack-worthy terminal path has completed yet.
  inFlight,

  /// The ack-worthy terminal path completed; a duplicate may re-ack.
  ackable,
}

/// Handle returned by [ConnectorMux.registerSink]; close it to detach the
/// sink (idempotent).
final class SinkRegistration {
  SinkRegistration._(this._mux, this._route, this._sink);

  final ConnectorMux _mux;
  final MailRoute _route;
  final MailSink _sink;
  bool _closed = false;

  /// Detaches the sink. Pending handlers already queued still run.
  void close() {
    if (_closed) return;
    _closed = true;
    _mux._removeSink(_route, _sink);
  }
}

/// The envelope mux (contract §3 demux + ordered outbound queue).
///
/// Inbound: [demux] validates, dedups by `msgId` (bounded, configurable
/// window — the SAME id that is the fanet1 frameId, contract v1.1) and
/// chains the matched sink per route. The window is never reset — dedup and
/// per-route ordering survive reconnects (AC2).
///
/// Outbound: [send] enqueues; the frames flush through the attached
/// [OutboundSender] strictly in insertion order. While no sender is
/// attached (upstream down) frames wait at the queue head; a sender failure
/// detaches and leaves the failed frame queued at the front — order never
/// reshuffles. [takePending] hands the queue out (used to spill into the
/// durable offline outbox).
///
/// Dedup bookkeeping also remembers WHEN each id was first seen
/// ([firstSeenAt]), so a redelivery storm shows its own period, and its
/// TERMINAL completion state ([MailCompletion], gh-2570): a duplicate of
/// an `ackable` id re-acks (idempotent relay ack — repairs a lost first
/// ack), a duplicate of an `inFlight` id stays coalesced and unacked,
/// and a same-id frame with a different route/ciphertext is a conflict
/// ([conflictsWithRemembered]) that never inherits the original's ack.
final class ConnectorMux {
  /// Builds a mux. [dedupWindow] bounds the seen-`msgId` ring (at-least-once
  /// redeliveries are recent; 4096 ids is generous). `onUnrouted` and
  /// `onInvalid` receive diagnostics for frames no sink claimed or frames
  /// failing §3 validation. [now] stamps first-seen times (injectable).
  ConnectorMux({
    this.dedupWindow = defaultDedupWindow,
    this.onUnrouted,
    this.onInvalid,
    this.onOutboundError,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// The default dedup window size.
  static const int defaultDedupWindow = 4096;

  /// Bounded window of recently seen `msgId`s.
  final int dedupWindow;

  /// Diagnostics hook for mail no sink claims.
  void Function(NetworkEnvelope envelope)? onUnrouted;

  /// Diagnostics hook for frames failing §3 validation.
  void Function(NetworkEnvelope envelope, List<String> problems)? onInvalid;

  /// Diagnostics hook for outbound sender failures (the failed frame stays
  /// queued at the head).
  void Function(NetworkEnvelope envelope, Object error)? onOutboundError;

  final DateTime Function() _now;
  final _sinks = <MailRoute, List<MailSink>>{};
  final _routeTails = <String, Future<void>>{};
  final _seen = SplayTreeSet<String>((a, b) => a.compareTo(b));
  final _seenOrder = Queue<String>();
  final _seenAt = <String, DateTime>{};

  /// Per-id terminal completion state (gh-2570): bounded by the same
  /// window as `_seen` — every mutation of `_seen` evicts/clears the
  /// matching entries here, so no unbounded state is added.
  final _completion = <String, MailCompletion>{};

  /// Per-id content fingerprint (gh-2570 E6): route + ciphertext digest
  /// of the FIRST acceptance; a same-id frame with a different digest is
  /// a conflict, not a benign duplicate. Bounded like `_completion`.
  final _fingerprints = <String, String>{};
  final _outbound = Queue<NetworkEnvelope>();
  final _pumpDone = <Completer<void>>{};
  OutboundSender? _sender;
  Future<void>? _activePump;
  bool _pumping = false;

  /// Registers [sink] for [route]; multiple sinks per route fan the frame
  /// out to all of them in registration order. Returns a [SinkRegistration]
  /// to detach with.
  SinkRegistration registerSink(MailRoute route, MailSink sink) {
    (_sinks[route] ??= []).add(sink);
    return SinkRegistration._(this, route, sink);
  }

  void _removeSink(MailRoute route, MailSink sink) {
    final sinks = _sinks[route];
    if (sinks == null) return;
    sinks.remove(sink);
    if (sinks.isEmpty) _sinks.remove(route);
  }

  /// Whether [msgId] was seen inside the dedup window (test seam).
  bool hasSeen(String msgId) => _seen.contains(msgId);

  /// When [msgId] was first accepted by [demux] (inside the dedup window);
  /// null for ids never seen or already evicted. Reported by the
  /// `[dm-trace] dedup_drop` line.
  DateTime? firstSeenAt(String msgId) => _seenAt[msgId];

  /// Whether [msgId] reached an ack-worthy terminal state ([MailCompletion
  /// .ackable], gh-2570). Unknown ids — never seen, released or evicted —
  /// fail safe as NON-ackable: a duplicate without remembered completion
  /// state never acks from a state that no longer exists.
  bool isAckable(String msgId) => _completion[msgId] == MailCompletion.ackable;

  /// Publishes the ack-worthy terminal state for [msgId] (gh-2570).
  ///
  /// Called by the ack-worthy terminal path BEFORE its first ack write, so
  /// a duplicate in a later event-loop turn can only RE-ack (idempotent),
  /// never ack early. Unknown ids are a no-op: a released or evicted id
  /// re-processes from scratch and the fresh attempt owns its own state.
  void markAckable(String msgId) {
    if (_completion.containsKey(msgId)) {
      _completion[msgId] = MailCompletion.ackable;
    }
  }

  /// Whether [envelope] reuses an in-window `msgId` with a DIFFERENT
  /// route/ciphertext than the remembered original (gh-2570 E6) — a
  /// conflict, not a benign duplicate: it must not be acked from the
  /// original's terminal state. Unknown ids report no conflict.
  bool conflictsWithRemembered(NetworkEnvelope envelope) {
    final remembered = _fingerprints[envelope.msgId];
    return remembered != null && remembered != _fingerprint(envelope);
  }

  DemuxOutcome demux(NetworkEnvelope envelope) {
    if (envelope.kind != NetworkEnvelopeKind.mail) {
      return DemuxOutcome.invalid;
    }
    final problems = envelope.validationErrors;
    if (problems.isNotEmpty) {
      onInvalid?.call(envelope, problems);
      return DemuxOutcome.invalid;
    }
    if (!_remember(envelope)) {
      return DemuxOutcome.duplicate;
    }
    final sinks = _sinksFor(envelope);
    if (sinks.isEmpty) {
      onUnrouted?.call(envelope);
      return DemuxOutcome.unrouted;
    }
    for (final sink in sinks) {
      _chain(envelope, sink);
    }
    return DemuxOutcome.delivered;
  }

  /// Forgets [msgId] so a redelivery is processed again (gh-2570).
  ///
  /// Dedup is for frames whose processing reached a TERMINAL state (acked,
  /// delivered, permanently rejected). A transient failure — a secure-store
  /// read error, a mailbox write error — deliberately leaves the frame
  /// unacked so the server redelivers it; without this release the retry
  /// demuxed as [DemuxOutcome.duplicate], was dropped without reprocessing
  /// and without an ack, and the frame looped in the server backlog
  /// forever (live incident 2026-12-05: a mymac DM redelivered at 10:01
  /// and 10:06 after a 09:57 decode failure, both `dedup_drop`).
  void release(String msgId) {
    _seen.remove(msgId);
    _seenAt.remove(msgId);
    _seenOrder.remove(msgId);
    _completion.remove(msgId);
    _fingerprints.remove(msgId);
  }

  bool _remember(NetworkEnvelope envelope) {
    final msgId = envelope.msgId;
    if (!_seen.add(msgId)) return false;
    _seenOrder.addLast(msgId);
    _seenAt[msgId] = _now().toUtc();
    _completion[msgId] = MailCompletion.inFlight;
    _fingerprints[msgId] = _fingerprint(envelope);
    while (_seenOrder.length > dedupWindow) {
      final evicted = _seenOrder.removeFirst();
      _seen.remove(evicted);
      _seenAt.remove(evicted);
      _completion.remove(evicted);
      _fingerprints.remove(evicted);
    }
    return true;
  }

  /// The credential-free identity of one mail frame: route +
  /// ciphertext digest. `from`/`ts` are deliberately excluded — the relay
  /// rewrites authenticated senders and re-stamps redeliveries (incident
  /// 8ff48b96), so they differ on legitimate redeliveries. Bounded to a
  /// 32-byte digest per in-window id.
  static String _fingerprint(NetworkEnvelope envelope) => sha256
      .convert(
        utf8.encode(
          '${envelope.network ?? ''}\x00${envelope.channel ?? ''}\x00'
          '${envelope.to ?? ''}\x00${envelope.ciphertext ?? ''}',
        ),
      )
      .toString();

  List<MailSink> _sinksFor(NetworkEnvelope envelope) {
    final exact =
        _sinks[MailRoute(
          network: envelope.network ?? '',
          channel: envelope.channel ?? '',
          to: envelope.to ?? '',
        )] ??
        const <MailSink>[];
    if (exact.isNotEmpty) return exact;
    final network = envelope.network ?? '';
    final channel = envelope.channel ?? '';
    final channelCatchAll =
        _sinks[MailRoute(network: network, channel: channel)] ??
        const <MailSink>[];
    if (channelCatchAll.isNotEmpty || !isDmChannel(channel)) {
      return channelCatchAll;
    }
    return _dmPrefixSinks(network, envelope.to ?? '');
  }

  List<MailSink> _dmPrefixSinks(String network, String to) {
    final exact =
        _sinks[MailRoute(network: network, channel: dmChannelPrefix, to: to)] ??
        const <MailSink>[];
    if (exact.isNotEmpty) return exact;
    return _sinks[MailRoute(network: network, channel: dmChannelPrefix)] ??
        const <MailSink>[];
  }

  void _chain(NetworkEnvelope envelope, MailSink sink) {
    final key = '${envelope.network}/${envelope.channel}/${envelope.to}';
    final previous = _routeTails[key] ?? Future<void>.value();
    final tail = previous
        .then((_) => sink(envelope))
        // A throwing sink must not poison the chain: later frames still run.
        .catchError((Object _) {});
    _routeTails[key] = tail;
    _trackSettle(tail);
  }

  void _trackSettle(Future<void> tail) {
    _pumpDone.add(Completer<void>()..complete(tail));
  }

  /// Resolves when every queued sink handler has settled and the outbound
  /// pump is idle (test seam for deterministic assertions).
  Future<void> settle() async {
    while (true) {
      final pump = _activePump;
      if (pump != null) {
        await pump;
        if (!identical(pump, _activePump)) continue;
      }
      final tails = _pumpDone.isEmpty
          ? const <Future<void>>[]
          : List<Future<void>>.of(
              _pumpDone.map((completer) => completer.future),
            );
      _pumpDone.clear();
      if (tails.isEmpty && identical(pump, _activePump)) break;
      await Future.wait<void>(tails);
    }
  }

  /// Attaches the ordered outbound sender; any queued frames flush
  /// immediately in insertion order.
  void attachOutbound(OutboundSender sender) {
    _sender = sender;
    _pump();
  }

  /// Detaches the outbound sender; queued frames stay in place. Idempotent.
  void detachOutbound() {
    _sender = null;
  }

  /// Whether an outbound sender is attached.
  bool get isOutboundAttached => _sender != null;

  /// Frames waiting in the outbound queue.
  int get pendingOutbound => _outbound.length;

  /// Enqueues [envelope] on the ordered outbound queue (insertion order is
  /// the send order — contract §3 preserves per-sender order) and kicks the
  /// pump when a sender is attached.
  void send(NetworkEnvelope envelope) {
    _outbound.addLast(envelope);
    _pump();
  }

  void _pump() {
    if (_pumping) return;
    final sender = _sender;
    if (sender == null) return;
    _pumping = true;
    final done = Completer<void>();
    _activePump = done.future;
    Future<void>(() async {
      while (_outbound.isNotEmpty && identical(_sender, sender)) {
        final head = _outbound.first;
        try {
          await sender(head);
        } on Object catch (error) {
          // Keep the failed frame at the head — order never reshuffles;
          // detach so later sends queue up instead of hammering.
          _sender = null;
          onOutboundError?.call(head, error);
          return;
        }
        _outbound.removeFirst();
      }
    }).whenComplete(() {
      if (identical(done.future, _activePump)) _activePump = null;
      _pumping = false;
      done.complete();
      if (_sender != null && _outbound.isNotEmpty) _pump();
    });
  }

  /// Hands out and clears every queued outbound frame, preserving order
  /// (used to spill the queue into the durable offline outbox when the
  /// upstream goes down).
  List<NetworkEnvelope> takePending() {
    final frames = List<NetworkEnvelope>.of(_outbound);
    _outbound.clear();
    return frames;
  }

  /// Detaches and drops pending state; sinks and dedup history are cleared.
  void dispose() {
    detachOutbound();
    _outbound.clear();
    _sinks.clear();
    _seen.clear();
    _seenOrder.clear();
    _seenAt.clear();
    _completion.clear();
    _fingerprints.clear();
    _routeTails.clear();
  }
}
