// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert' show jsonEncode, utf8;
import 'dart:typed_data' show Uint8List;

import 'package:fa/services/app_log.dart';
import 'package:flutter/foundation.dart';

/// gh-2620 inter-panel messaging: the host-routed, typed channel between
/// open apps (panel↔panel). The hub is the HOST side — senders address a
/// target by app id, the host stamps the real sender (a `from` can never
/// be spoofed) and delivers `{from, type, payload}` envelopes.
///
/// Fence (gh-2620 I7/AC11): the `panels` permission must hold on BOTH
/// sides; the receiving target declares `acceptsFrom` — an undeclared
/// sender is dropped with a host log, never delivered. Payloads are data,
/// never code (I6): JSON-serializable only, capped at 64 KiB. Delivery is
/// ordered per sender↔target pair, at-most-once, with a per-pair queue
/// cap ([pairQueueCap]) — the oldest pending message drops and the target
/// receives a typed `__backpressure` notice (E9).
final class PanelMessageHub {
  PanelMessageHub({int payloadLimitBytes = 64 * 1024, this.onLog})
    : _payloadLimitBytes = payloadLimitBytes;

  /// JSON bytes a single payload may carry (gh-2620: ≤ 64 KiB; AC11's
  /// 100 KiB probe must reject typed).
  final int _payloadLimitBytes;

  /// The host log sink (undeclared sender / backpressure findings are
  /// logged, never silent).
  final void Function(String message)? onLog;

  /// The pending-message cap per sender↔target pair (E9: a flood of
  /// posts cannot starve the shell — queue cap 32, oldest dropped).
  static const int pairQueueCap = 32;

  /// The system envelope type the target receives when its per-pair
  /// queue overflowed: `{type: '__backpressure', payload: {dropped, from}}`.
  static const String backpressureNoticeType = '__backpressure';

  final Map<String, PanelMessageTarget> _targets = {};

  /// Pending (undelivered) envelopes per target, in arrival order — the
  /// drain pops from the front, so per-pair ordering holds.
  final Map<String, List<_PendingPanelMessage>> _pending = {};

  /// Per-pair pending counts (`from→to`) — the E9 cap counter.
  final Map<String, int> _pendingByPair = {};

  /// The in-flight drain per target (one sequential loop; keeps delivery
  /// ordered per target, hence per pair).
  final Map<String, Future<void>> _draining = {};

  /// Registers (or replaces) a delivery target — the shell wires a panel
  /// app's target when the panel opens and unregisters on close, so a
  /// closed panel rejects with [PanelSendRejection.targetNotOpen].
  void register(PanelMessageTarget target) {
    _targets[target.appId] = target;
  }

  /// The registered target ids (the shell reconciles on registry
  /// changes — a closed panel's target drops with it, so the next post
  /// resolves typed `target-not-open`).
  Iterable<String> get registeredIds => _targets.keys;

  /// Removes a target (panel closed). Its pending queue drops — the
  /// messages were at-most-once for a live target.
  void unregister(String appId) {
    _targets.remove(appId);
    final queue = _pending.remove(appId);
    if (queue == null) return;
    for (final message in queue) {
      final pair = _pairKey(message.from, appId);
      _pendingByPair[pair] = (_pendingByPair[pair] ?? 0) - 1;
    }
  }

  /// Sends one message. Resolves after the target's drain handed the
  /// envelope over (ordered, at-most-once) — a flooded target backs this
  /// up until the E9 cap turns the post into the typed backpressure path.
  Future<PanelSendOutcome> send({
    required String from,
    required String to,
    required String type,
    Object? payload,
  }) async {
    if (from.isEmpty || type.isEmpty) {
      return PanelSendOutcome.rejected(PanelSendRejection.invalidArgument);
    }
    // E8: messaging to "self" is a typed no-op (one instance per app),
    // never a loop.
    if (from == to) {
      return PanelSendOutcome.rejected(PanelSendRejection.selfNoOp);
    }
    final payloadBytes = _encodePayload(payload);
    if (payloadBytes == null) {
      return PanelSendOutcome.rejected(PanelSendRejection.invalidArgument);
    }
    if (payloadBytes.length > _payloadLimitBytes) {
      return PanelSendOutcome.rejected(PanelSendRejection.payloadTooLarge);
    }
    final target = _targets[to];
    if (target == null) {
      return PanelSendOutcome.rejected(PanelSendRejection.targetNotOpen);
    }
    // I7: the `panels` permission must hold on BOTH sides.
    if (!target.panelsPermitted) {
      _log(
        'panel message "$type" from "$from" to "$to" dropped: the '
        'target has no panels permission',
      );
      return PanelSendOutcome.rejected(PanelSendRejection.notAccepted);
    }
    // I7: addressing is gated by the target's acceptsFrom declaration —
    // undeclared senders drop with a host log.
    if (!target.acceptsFrom.contains(from)) {
      _log(
        'panel message "$type" from "$from" dropped: "$to" does not '
        'declare it in acceptsFrom',
      );
      return PanelSendOutcome.rejected(PanelSendRejection.notAccepted);
    }
    final backpressured = _enforcePairCap(from, to);
    final envelope = <String, Object?>{
      'from': from,
      'type': type,
      'payload': payload,
    };
    _enqueue(target, _PendingPanelMessage(from: from, envelope: envelope));
    await _draining[to];
    return backpressured
        ? PanelSendOutcome.acceptedBackpressured()
        : PanelSendOutcome.acceptedNow();
  }

  /// E9: at [pairQueueCap] pending messages for a pair, the OLDEST drops
  /// and the target receives the typed backpressure notice ahead of the
  /// flood tail. Returns whether a drop happened.
  bool _enforcePairCap(String from, String to) {
    final key = _pairKey(from, to);
    final queue = _pending[to];
    if (queue == null) return false;
    if ((_pendingByPair[key] ?? 0) < pairQueueCap) return false;
    final oldest = queue.indexWhere((message) => message.from == from);
    if (oldest < 0) return false;
    queue.removeAt(oldest);
    _pendingByPair[key] = (_pendingByPair[key] ?? 1) - 1;
    _log(
      'panel message queue for pair "$from"→"$to" overflowed '
      '(${PanelMessageHub.pairQueueCap} cap) — the oldest message '
      'dropped',
    );
    // The typed notice rides the same queue (front) so the target learns
    // about the drop in order.
    queue.insert(
      0,
      _PendingPanelMessage(
        from: from,
        envelope: <String, Object?>{
          'from': from,
          'type': PanelMessageHub.backpressureNoticeType,
          'payload': <String, Object?>{'dropped': 1},
        },
      ),
    );
    return true;
  }

  void _enqueue(PanelMessageTarget target, _PendingPanelMessage message) {
    final queue = _pending.putIfAbsent(target.appId, () => []);
    queue.add(message);
    _pendingByPair[_pairKey(message.from, target.appId)] =
        (_pendingByPair[_pairKey(message.from, target.appId)] ?? 0) + 1;
    if (_draining.containsKey(target.appId)) return;
    final drain = _drainQueue(target);
    _draining[target.appId] = drain;
  }

  Future<void> _drainQueue(PanelMessageTarget target) async {
    try {
      while (true) {
        final queue = _pending[target.appId];
        if (queue == null || queue.isEmpty) return;
        final message = queue.removeAt(0);
        final key = _pairKey(message.from, target.appId);
        _pendingByPair[key] = (_pendingByPair[key] ?? 1) - 1;
        try {
          await target.deliver(message.envelope);
        } on Object catch (error) {
          _log('panel message delivery to "${target.appId}" failed: $error');
        }
      }
    } finally {
      _draining.remove(target.appId);
    }
  }

  String _pairKey(String from, String to) => '$from\u0000$to';

  /// JSON-encodes the payload (I6: data, never code); null when the
  /// payload is not JSON-serializable.
  Uint8List? _encodePayload(Object? payload) {
    try {
      return Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    } on Object {
      return null;
    }
  }

  void _log(String message) {
    AppLog.i('panels', message);
    onLog?.call(message);
  }
}

/// One queued envelope plus the identity the drain needs to keep the
/// per-pair counters honest.
final class _PendingPanelMessage {
  const _PendingPanelMessage({required this.from, required this.envelope});

  final String from;
  final Map<String, Object?> envelope;
}

/// Why a send did not deliver. Typed — bridge callers resolve the stable
/// codes, never prose.
enum PanelSendRejection {
  /// The target app is not open (or unknown) — AC10's offline state.
  targetNotOpen,

  /// The sender addressed itself (E8: typed no-op, not a loop).
  selfNoOp,

  /// The payload exceeded the 64 KiB JSON budget (AC11).
  payloadTooLarge,

  /// The fence dropped the message: the target does not declare the
  /// sender in `acceptsFrom`, or lacks the `panels` permission (I7).
  /// Dropped with a host log — never delivered.
  notAccepted,

  /// The payload was not JSON-serializable (I6: data, never code).
  invalidArgument,
}

/// The typed result of [PanelMessageHub.send].
final class PanelSendOutcome {
  const PanelSendOutcome.acceptedNow()
    : accepted = true,
      backpressured = false,
      rejection = null;

  const PanelSendOutcome.acceptedBackpressured()
    : accepted = true,
      backpressured = true,
      rejection = null;

  const PanelSendOutcome.rejected(this.rejection)
    : accepted = false,
      backpressured = false;

  /// The message was queued for delivery (at-most-once still applies:
  /// the target may fail to consume it).
  final bool accepted;

  /// E9: the queue overflowed while posting — the oldest pending message
  /// of this pair dropped and the target received the typed
  /// `__backpressure` notice.
  final bool backpressured;

  final PanelSendRejection? rejection;
}

/// A routing endpoint the hub delivers envelopes to. The shell wires one
/// per open panel app: a JSR target delivers into its engine's reserved
/// `panels.message` event; an embedded module delivers through its
/// [PanelMessaging] listeners.
final class PanelMessageTarget {
  const PanelMessageTarget({
    required this.appId,
    required this.deliver,
    this.acceptsFrom = const [],
    this.panelsPermitted = true,
  });

  final String appId;

  /// Hands one host-stamped envelope `{from, type, payload}` to the app.
  final Future<void> Function(Map<String, Object?> envelope) deliver;

  /// The app ids whose messages this target accepts (its manifest
  /// `acceptsFrom`); empty accepts NOTHING (deny by default).
  final List<String> acceptsFrom;

  /// Whether the target declares the `panels` permission (I7: both
  /// sides).
  final bool panelsPermitted;
}

/// The embedded modules' symmetric Dart API (gh-2620): `send`/`listen`
/// over the shell's [PanelMessageHub]. An in-process module never rides
/// the JS bridge — this is its messaging surface (I3/I5).
final class PanelMessaging {
  PanelMessaging({required PanelMessageHub hub, required String appId})
    : _hub = hub,
      _appId = appId;

  final PanelMessageHub _hub;
  final String _appId;
  final Set<_PanelMessagingListener> _listeners = {};

  /// Sends one message to another open app (host-stamped `from` = this
  /// app id — the twin cannot spoof another sender, same as the bridge).
  Future<PanelSendOutcome> send({
    required String to,
    required String type,
    Object? payload,
  }) => _hub.send(from: _appId, to: to, type: type, payload: payload);

  /// Listens for envelopes addressed to this app. Returns the
  /// subscription (cancel to stop listening).
  PanelMessagingSubscription listen(
    void Function(Map<String, Object?> envelope) onMessage,
  ) {
    final listener = _PanelMessagingListener(this, onMessage);
    _listeners.add(listener);
    return listener;
  }

  /// The hub-side delivery hook: fan the envelope out to the listeners.
  Future<void> deliver(Map<String, Object?> envelope) async {
    for (final listener in _listeners.toList()) {
      listener.fire(envelope);
    }
  }

  void _removeListener(_PanelMessagingListener listener) {
    _listeners.remove(listener);
  }
}

/// A live listener registration ([PanelMessaging.listen]).
abstract interface class PanelMessagingSubscription {
  void cancel();
}

final class _PanelMessagingListener implements PanelMessagingSubscription {
  _PanelMessagingListener(this._owner, this._onMessage);

  final PanelMessaging _owner;
  final void Function(Map<String, Object?> envelope) _onMessage;
  bool _cancelled = false;

  void fire(Map<String, Object?> envelope) {
    if (_cancelled) return;
    _onMessage(envelope);
  }

  @override
  void cancel() {
    _cancelled = true;
    _owner._removeListener(this);
  }
}
