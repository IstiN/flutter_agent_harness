/// Permit gate for bounded tool-call concurrency (gh-2645).
///
/// Two users:
/// - the agent loop's parallel batch executor — a tool that declares
///   [max concurrency](ToolConcurrencyGate) via `AgentTool.maxConcurrent`
///   queues its surplus calls instead of starting them all at once (the
///   gh-2645 ask: N parallel media probes on a phone must queue, not
///   stampede);
/// - the isolate media pipeline executor — the decode back-pressure budget
///   (each full-res decode holds tens of MB of RGBA; unbounded parallel
///   decode is the jetsam signature from the ticket).
///
/// Fair FIFO: at most [maxPermits] concurrent holders, the rest queued in
/// acquisition order. `acquire` is cancel-aware: a queued acquirer whose
/// [CancelToken] cancels leaves the queue (releasing nothing — it never
/// held a permit) and rethrows as [CancelledException], so Stop never
/// waits behind a queue it asked to abandon.
library;

import 'dart:async';

import '../cancel_token.dart';

final class ToolConcurrencyGate {
  ToolConcurrencyGate({required int maxPermits})
    : assert(maxPermits > 0, 'maxPermits must be positive'),
      maxPermits = maxPermits;

  /// Permits in circulation (held + handed off to waiters).
  final int maxPermits;

  int _running = 0;
  final _waiters = <Completer<void>>[];

  /// Permits currently held.
  int get running => _running;

  /// Acquisitions queued behind a full gate.
  int get waiting => _waiters.length;

  /// Takes one permit, queueing behind earlier acquirers when full. When
  /// [cancelToken] cancels while queued, the acquirer is removed from the
  /// queue and the future completes with [CancelledException].
  Future<void> acquire([CancelToken? cancelToken]) {
    if (_running < maxPermits) {
      _running++;
      return Future<void>.value();
    }
    final completer = Completer<void>();
    _waiters.add(completer);
    if (cancelToken != null) {
      unawaited(
        cancelToken.onCancel.then((_) {
          final index = _waiters.indexOf(completer);
          if (index < 0) return; // permit already handed off — nothing held
          _waiters.removeAt(index);
          completer.completeError(CancelledException(cancelToken.cancelReason));
        }),
      );
    }
    return completer.future;
  }

  /// Returns one held permit; hands it to the longest-queued waiter.
  void release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete();
      return;
    }
    if (_running > 0) _running--;
  }
}
