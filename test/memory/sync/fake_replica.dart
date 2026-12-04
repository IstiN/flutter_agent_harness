// Test helper (not a test entry point): the fake hosted replica for the
// sync-controller ITs. See memory_sync_controller_test.dart.
library;

import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_offline_queue.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_replica.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_sync_controller.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_sync_event.dart';

export 'package:flutter_agent_harness/src/memory/sync/memory_sync_event.dart'
    show MemoryClock, MemorySyncEvent, SyncOpKind, SyncStamp;

/// A fake hosted replica for the sync-controller ITs: in-memory event
/// log, injectable reachability and push failures (E1/E5), shareable by
/// several runners to exercise cross-runner propagation (AC1-AC3).
final class FakeMemoryReplica implements MemoryReplica {
  FakeMemoryReplica({
    this.reachable = true,
    Object? pushError,
    int pageSize = 200,
  }) : pullPageSize = pageSize;

  /// Whether the backend answers at all (E1).
  bool reachable;

  /// When non-null, pushes fail with this error object (E5: an auth
  /// failure mid-leg). Reset to null to simulate the reconnect.
  Object? pushError;

  /// Page size the pull returns (the ITs force real pagination).
  final int pullPageSize;

  /// The server-side log (append-only, like the real event file).
  final List<MemorySyncEvent> log = [];

  int get pushCalls => _pushCalls;
  int _pushCalls = 0;

  @override
  Future<bool> isReachable() async => reachable;

  @override
  Future<ReplicaPullPage> pull({int cursor = 0, int pageSize = 200}) async {
    final size = pageSize == 200 ? pullPageSize : pageSize;
    final slice = <MemorySyncEvent>[];
    var i = cursor;
    for (; i < log.length && slice.length < size; i++) {
      slice.add(log[i]);
    }
    return ReplicaPullPage(
      events: slice,
      nextCursor: i < log.length ? i : null,
    );
  }

  @override
  Future<void> push(Iterable<MemorySyncEvent> events) async {
    _pushCalls++;
    if (!reachable) throw StateError('store unreachable');
    final error = pushError;
    if (error != null) throw error;
    log.addAll(events);
  }
}

/// Records what the sync controller applies to the local cache.
final class RecordingAplier {
  final adds = <MemorySyncEvent>[];
  final deletes = <(String, SyncStamp)>[];

  Future<void> onRemoteAdd(MemorySyncEvent event) async => adds.add(event);
  Future<void> onRemoteDelete(String noteId, SyncStamp stamp) async =>
      deletes.add((noteId, stamp));
}

/// A wired controller + durable queue + aplier triple over [replica];
/// each runner gets its own env root so queues never collide.
({
  MemorySyncController controller,
  MemoryOfflineQueue queue,
  RecordingAplier aplier,
})
wired(
  FakeMemoryReplica replica, {
  required String runnerId,
  int clockSeed = 0,
  int maxNoteBytes = 64 * 1024,
  void Function(String message)? onDegrade,
}) {
  final env = MemoryExecutionEnv(cwd: '/work-$runnerId');
  final clock = MemoryClock(runnerId: runnerId, seed: clockSeed);
  final queue = MemoryOfflineQueue(
    env: env,
    root: '/work-$runnerId/.fah/memory/sync',
  );
  final aplier = RecordingAplier();
  final controller = MemorySyncController(
    replica: replica,
    queue: queue,
    clock: clock,
    onRemoteAdd: aplier.onRemoteAdd,
    onRemoteDelete: aplier.onRemoteDelete,
    maxNoteBytes: maxNoteBytes,
    onDegrade: onDegrade,
  );
  return (controller: controller, queue: queue, aplier: aplier);
}
