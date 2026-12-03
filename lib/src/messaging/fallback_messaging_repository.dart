/// Hub-primary, file-fallback composition for the agent messaging fabric
/// (issue #27 phase 1): the hub is the live transport, the file inboxes
/// remain the offline fallback. Both implementations stay behind the
/// existing [MessagingRepository] contract — the agent-loop seams
/// (`externalSteeringSource`, idle wake, `mailboxPrefix`) are untouched.
///
/// * `send` asks the primary whether it can deliver the recipient
///   ([RoutingMessagingRepository.resolveTarget]); a hub-shaped recipient
///   goes hub-ward, everything else (and every hub failure) lands in the
///   file fabric exactly as before. While the hub is down, file-bound mail
///   is tracked and FORWARDED on the next connected call (at-least-once;
///   the inbox probe and every send trigger the flush, so a reconnect
///   drains the queue within one probe tick).
/// * `peek`/`drain` merge the primary's inbox into [primaryMailbox]'s drain
///   only — the one fabric mailbox the hub identity owns. Subagent drains
///   never touch the hub, so a child cannot steal hub mail.
/// * `directory` merges both views; a file entry wins on id collision.
library;

import 'agent_message.dart';
import 'messaging_repository.dart';

typedef ResolveFailureVerdict = (String?, bool);

/// Capability of a primary repository that routes by recipient: it can say
/// whether [toId] is deliverable through it and return the CANONICAL target
/// id (a display name resolved to the peer id, a channel passed through).
/// Null means "not mine" — the recipient belongs to the file fabric (or the
/// primary is not connected). Implementations must be cheap to call and
/// never throw for a null answer.
abstract interface class RoutingMessagingRepository {
  /// Whether the live transport is currently usable. A false answer routes
  /// everything to the fallback.
  bool get isConnected;

  /// The canonical target id for [toId] on this transport, or null when
  /// [toId] is not deliverable here (unknown recipient, transport down).
  Future<String?> resolveTarget(String toId);
}

/// Capability of a primary repository that knows when its routing roster
/// is trustworthy. A hub primary's roster cannot answer ownership
/// questions right after (re)connect: a hub restart empties the registry
/// and peers re-hello on their own reconnect backoff, so an early snapshot
/// legitimately lacks peers that are about to return. Implementations
/// report `rosterSettled` false until the roster can confirm a miss
/// (their own re-welcome plus a warm-up window is the restart witness).
/// Primaries that do not advertise the capability are treated as settled.
abstract interface class RosterSettleness {
  /// Whether misses from [RoutingMessagingRepository.resolveTarget] are
  /// conclusive ownership evidence right now. False while the roster is
  /// still warming up after (re)connection.
  bool get rosterSettled;
}

/// How long after a primary's own (re)welcome its hub roster cannot
/// answer ownership questions. A hub restart empties the registry and
/// every peer re-hellos on its own reconnect backoff (1s → 2s → 4s …),
/// so a roster snapshot taken seconds after a restart legitimately lacks
/// peers that are about to return (gh-2471: the fabric flushed queued
/// mail off such a snapshot and stranded it in the file inbox). Five
/// seconds rides out the first three backoff steps; misses after it are
/// conclusive ownership evidence again (the collision guard).
const Duration hubRosterWarmup = Duration(seconds: 5);

/// A [MessagingRepository] composing a primary (hub) transport with a
/// fallback (file) fabric. See the library docs for the routing rules.
// ignore_for_file: prefer_initializing_formals
final class FallbackMessagingRepository
    implements
        MessagingRepository,
        RoutingMessagingRepository,
        SelectiveMessagingRepository {
  FallbackMessagingRepository({
    required MessagingRepository primary,
    required MessagingRepository fallback,
  }) : _primary = primary,
       _fallback = fallback;
  final MessagingRepository _primary;
  final MessagingRepository _fallback;

  /// The fabric mailbox whose drain merges hub mail — the hub identity's
  /// own address (`<sessionId>/main`). The host wires it after construction
  /// (the mailbox prefix exists only once a session does). Null or a null
  /// answer = pure-file drains.
  String? Function()? primaryMailbox;

  /// Recipient -> message ids this repository queued into the file fabric
  /// while the hub path was unavailable, pending forward-on-reconnect.
  final _pendingForward = <String, Set<String>>{};

  /// The primary as a router, when it advertises the capability.
  RoutingMessagingRepository? get _router =>
      _primary is RoutingMessagingRepository
      ? _primary as RoutingMessagingRepository
      : null;

  /// Whether the router's roster can settle ownership right now. A
  /// primary that does not advertise [RosterSettleness] is trusted
  /// (today's behavior); a hub primary fresh off a (re)welcome reports
  /// unsettled — a hub restart empties the registry and peers re-hello
  /// on their own backoff, so an early "recipient absent" is not
  /// evidence the file fabric owns the mail (gh-2471 strand).
  bool get _rosterSettled =>
      _router is! RosterSettleness ||
      (_router as RosterSettleness).rosterSettled;

  /// The composite routes as its primary routes: connected only when the
  /// hub is, resolvable only for hub roster targets (or channels). This is
  /// what lets recipient guards consult the fabric without knowing DAP.
  @override
  bool get isConnected => _router?.isConnected ?? false;

  @override
  Future<String?> resolveTarget(String toId) => _safeResolve(toId);

  @override
  Future<void> send(AgentMessage message) async {
    await _flushQueued();
    final target = await _safeResolve(message.toId);
    if (target != null && await _sendPrimary(message, target)) return;
    if (target == null && message.toId.startsWith('#')) {
      // Channels exist only on the hub; a file mailbox nobody polls would
      // be a silent dead drop. Honest failure instead.
      throw StateError(
        'hub not connected — channel ${message.toId} is undeliverable',
      );
    }
    await _fallback.send(message);
    _trackForForward(message);
  }

  /// Attempts the live primary. Terminal channel refusals escape; ordinary
  /// transport failures return false so the caller can queue file fallback.
  Future<bool> _sendPrimary(AgentMessage message, String target) async {
    try {
      await _primary.send(_retarget(message, target));
      return true;
    } on ChannelDeliveryException {
      // Actionable by the caller, not a transient transport failure. Never
      // hide it in a file mailbox no channel consumer polls.
      rethrow;
    } on Object {
      // Whois race/evicted socket: the forwarder retries after reconnect.
      return false;
    }
  }

  /// Rewrites [message]'s recipient to the resolved [target], keeping the
  /// identity (id) stable so recipients dedupe across retried deliveries.
  AgentMessage _retarget(AgentMessage message, String target) => AgentMessage(
    id: message.id,
    fromId: message.fromId,
    toId: target,
    text: message.text,
    sentAt: message.sentAt,
    hops: message.hops,
    kind: message.kind,
  );

  Future<String?> _safeResolve(String toId) async {
    final router = _router;
    if (router == null || !router.isConnected) return null;
    try {
      return await router.resolveTarget(toId);
    } on Object {
      return null;
    }
  }

  /// Resolves through the routing primary and reports whether the QUERY
  /// itself failed (drop/timeout mid-query — the primary rethrows, e.g.
  /// the lib hub router's presence door or bin adapter's roster call).
  /// `(null, false)` is a CONFIRMED roster miss — the connected primary
  /// answered and does not know the recipient; `(null, true)` means the
  /// roster could not be consulted and the answer is unknown. The flush
  /// may untrack only on a confirmed miss: a failed query keeps the
  /// queue for the next connected call (gh-1838 hostile-env strand —
  /// a query failure used to untrack queued hub mail permanently).
  Future<ResolveFailureVerdict> _resolveOrQueryFailure(String toId) async {
    final router = _router;
    if (router == null || !router.isConnected) return (null, false);
    try {
      return (await router.resolveTarget(toId), false);
    } on Object {
      return (null, true);
    }
  }

  void _trackForForward(AgentMessage message) => _pendingForward
      .putIfAbsent(message.toId, () => <String>{})
      .add(message.id);

  /// Forwards file-queued hub mail on a live primary. Cheap no-op when
  /// nothing is tracked or the hub is down — and while the hub is down
  /// NOTHING is untracked: a disconnected resolve cannot tell "not a hub
  /// peer" from "not connected yet", so the queue survives until a
  /// connected call forwards it. Called opportunistically from every send
  /// and from `peek`/`drain` — the CLI's 2s inbox probe makes the
  /// post-reconnect flush immediate without any timer or stream wiring.
  Future<void> _flushQueued() async {
    final router = _router;
    if (_pendingForward.isEmpty) return;
    if (router == null || !router.isConnected) return;
    for (final entry in _pendingForward.entries.toList()) {
      final recipient = entry.key;
      final (target, queryFailed) = await _resolveOrQueryFailure(recipient);
      if (target == null) {
        if (!queryFailed && _rosterSettled) {
          // Connected, the roster answered without this recipient, and
          // the roster is in a state to know: the file fabric owns this
          // mail — stop tracking, never forward it. An unsettled roster
          // (fresh off a hub restart) cannot confirm a miss: peers are
          // still re-helloing, so the queue survives for the next
          // connected call (gh-2471: the mail used to be untracked here
          // and stranded forever).
          _pendingForward.remove(recipient);
        }
        // A failed roster query is "unknown, retry later" — keep tracking.
        // An unsettled miss is the same: unknown, retry later.
        continue;
      }
      final pending = await _safePeek(recipient);
      final ours = [
        for (final message in pending)
          if (entry.value.contains(message.id)) message,
      ];
      var forwarded = 0;
      for (final message in ours) {
        try {
          await _primary.send(_retarget(message, target));
          forwarded++;
        } on Object {
          break; // keep the rest queued; the next connected call retries
        }
      }
      if (forwarded == 0) continue;
      final forwardedIds = ours.take(forwarded).map((m) => m.id).toSet();
      await _removeFromFileInbox(recipient, forwardedIds);
      entry.value.removeAll(forwardedIds);
      if (entry.value.isEmpty) _pendingForward.remove(recipient);
    }
  }

  /// Removes the forwarded copies from the recipient's file inbox so a
  /// file-polling peer never sees the mail twice. Drain-and-rewrite: the
  /// message id is the file name, so survivors come back unchanged and in
  /// order. A crash between hub-send and removal duplicates the message —
  /// the drain merge dedupes (by id, and by sender+time+body for the hub's
  /// re-wrapped frames), so the peer sees it once (at-least-once).
  Future<void> _removeFromFileInbox(
    String recipient,
    Set<String> forwardedIds,
  ) async {
    try {
      final all = await _fallback.drain(recipient);
      for (final message in all) {
        if (!forwardedIds.contains(message.id)) await _fallback.send(message);
      }
    } on Object {
      // Best-effort cleanup; the copy left behind dedupes by id anyway.
    }
  }

  Future<List<AgentMessage>> _safePeek(String agentId) async {
    try {
      return await _fallback.peek(agentId);
    } on Object {
      return const [];
    }
  }

  /// Whether [agentId] is the hub identity's fabric mailbox (the one drain
  /// that merges hub mail).
  bool _isPrimaryMailbox(String agentId) =>
      primaryMailbox != null && primaryMailbox!() == agentId;

  @override
  Future<List<AgentMessage>> peek(String agentId) async {
    await _flushQueued();
    final fileMessages = await _safePeek(agentId);
    if (!_isPrimaryMailbox(agentId)) return fileMessages;
    final hubMessages = await _safeInbox(agentId, consume: false);
    return _merge(hubMessages, fileMessages);
  }

  @override
  Future<List<AgentMessage>> drain(String agentId) async {
    await _flushQueued();
    final fileMessages = await _fallback.drain(agentId);
    if (!_isPrimaryMailbox(agentId)) return fileMessages;
    final hubMessages = await _safeInbox(agentId, consume: true);
    return _merge(hubMessages, fileMessages);
  }

  @override
  Future<List<AgentMessage>> drainById(
    String agentId,
    Set<String> messageIds,
  ) async {
    final includePrimary = _isPrimaryMailbox(agentId);
    final fallback = _fallback;
    final primary = _primary;
    if (fallback is! SelectiveMessagingRepository ||
        (includePrimary && primary is! SelectiveMessagingRepository)) {
      throw StateError('the messaging fabric cannot drain pending mail by id');
    }
    if (messageIds.isEmpty) return const [];
    await _flushQueued();
    final fileMessages = await fallback.drainById(agentId, messageIds);
    if (!includePrimary) return fileMessages;
    // Unlike the passive steering drain, an explicit destructive command
    // must not report success when one side failed. User copies are already
    // queued, so propagating this failure is crash-safe and retryable.
    final hubMessages = await (primary as SelectiveMessagingRepository)
        .drainById(agentId, messageIds);
    return _merge(hubMessages, fileMessages);
  }

  /// The primary inbox, never throwing — the steering contract requires an
  /// empty-list answer over a broken transport.
  Future<List<AgentMessage>> _safeInbox(
    String agentId, {
    required bool consume,
  }) async {
    try {
      return consume
          ? await _primary.drain(agentId)
          : await _primary.peek(agentId);
    } on Object {
      return const [];
    }
  }

  /// Oldest-first merge of both transports' inboxes. Dedup on two keys:
  /// the message id (stable across retried deliveries), and — because the
  /// hub wire assigns each frame a FRESH id per delivery — the
  /// sender+timestamp+body tuple, so a re-wrapped or redelivered hub frame
  /// still collapses onto its stable-id copy (at-least-once forwarding).
  List<AgentMessage> _merge(
    List<AgentMessage> hubMessages,
    List<AgentMessage> fileMessages,
  ) {
    final seen = <String>{};
    final seenBodies = <String>{};
    return [
      for (final message in [...hubMessages, ...fileMessages])
        if (seen.add(message.id) &&
            seenBodies.add(
              '${message.fromId}|${message.sentAt}|${message.text}',
            ))
          message,
    ]..sort((a, b) {
      final byTime = a.sentAt.compareTo(b.sentAt);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });
  }

  @override
  Future<void> register(
    String agentId, {
    String? sessionName,
    List<AgentCapability> capabilities = const [],
  }) async {
    await _fallback.register(
      agentId,
      sessionName: sessionName,
      capabilities: capabilities,
    );
    try {
      await _primary.register(
        agentId,
        sessionName: sessionName,
        capabilities: capabilities,
      );
    } on Object {
      // Best-effort: hub presence rides the signed hello, a failed
      // announce must not break session startup.
    }
  }

  @override
  Future<void> touch(String agentId, {bool busy = false}) async {
    await _fallback.touch(agentId, busy: busy);
    try {
      await _primary.touch(agentId, busy: busy);
    } on Object {
      // Best-effort heartbeat.
    }
  }

  @override
  Future<List<MailboxEntry>> directory() async {
    final entries = await _fallback.directory();
    try {
      final ids = {for (final entry in entries) entry.id};
      for (final entry in await _primary.directory()) {
        // File truth wins on collision: a local mailbox is drained locally.
        if (!ids.add(entry.id)) continue;
        entries.add(entry);
      }
    } on Object {
      // A broken primary hides only its own peers.
    }
    return entries;
  }
}
