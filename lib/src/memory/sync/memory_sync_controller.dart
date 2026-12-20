/// The gh-2607 memory sync controller: the drain-on-connect engine between
/// a local cache and a hosted replica.
///
/// Write path (write-through + queue): the local cache wrote the note
/// first; [replicateAdd]/[replicateDelete] mint a stamped event, enqueue
/// it durably ([MemoryOfflineQueue] — never a silent drop, E1) and push
/// immediately when the store answers. A failed push keeps the op queued
/// with a visible warning (E5).
///
/// Connect path ([sync]): drain the queue in mint order (ack on accepted
/// push; a mid-drain failure stops the drain), then pull the replica's
/// log page by page and apply every event through the slot-max merge
/// rules ([MemoryReplicaState]):
///
/// - at-least-once delivery is exactly-once (op ids are remembered);
/// - a delete beats an add at an equal-or-older stamp — a stale add
///   racing a delete never resurrects (AC3);
/// - a strictly newer same-id add replaces the live note — the in-place
///   `memory_update` path — while a duplicate op id stays a no-op;
/// - two runners writing different notes concurrently both survive (E2).
///
/// Every remote pull lifts the local clock (the Lamport receive rule),
/// so the next local event outranks everything observed — no wall clock
/// anywhere (E7). Note size is enforced at mint time: an oversized note
/// is an explicit [ArgumentError], never a truncation (E4).
library;

import 'dart:convert';

import 'memory_offline_queue.dart';
import 'memory_replica.dart';
import 'memory_replica_merge.dart';
import 'memory_sync_event.dart';

/// One [MemorySyncController.sync] round.
final class MemorySyncOutcome {
  const MemorySyncOutcome({
    required this.offline,
    required this.pushed,
    required this.pulled,
  });

  /// True when the replica was unreachable this round (E1: the tools
  /// keep working on the local cache).
  final bool offline;

  /// Queued events accepted by the store this round.
  final int pushed;

  /// Remote events applied (dedup included) this round.
  final int pulled;
}

/// The sync engine (see the library docs).
final class MemorySyncController {
  MemorySyncController({
    required MemoryReplica replica,
    required MemoryOfflineQueue queue,
    required MemoryClock clock,
    required Future<void> Function(MemorySyncEvent event) onRemoteAdd,
    required Future<void> Function(String noteId, SyncStamp stamp)
    onRemoteDelete,
    this.maxNoteBytes = 64 * 1024,
    this.onDegrade,
  }) : _replica = replica, // ignore: prefer_initializing_formals
       // ignore: prefer_initializing_formals
       _queue = queue,
       // ignore: prefer_initializing_formals
       _clock = clock,
       // ignore: prefer_initializing_formals
       _onRemoteAdd = onRemoteAdd,
       // ignore: prefer_initializing_formals
       _onRemoteDelete = onRemoteDelete {
    _state.observeInto(clock);
  }

  /// Explicit note size cap (E4).
  final int maxNoteBytes;

  /// Degrade breadcrumbs: offline falls, queued-after-failure warnings.
  final void Function(String message)? onDegrade;

  final MemoryReplica _replica;
  final MemoryOfflineQueue _queue;
  final MemoryClock _clock;
  final Future<void> Function(MemorySyncEvent event) _onRemoteAdd;
  final Future<void> Function(String noteId, SyncStamp stamp) _onRemoteDelete;

  /// The merged view of every event this replica minted or pulled — the
  /// conflict-free deletion contract lives here.
  final MemoryReplicaState _state = MemoryReplicaState();

  /// Pull cursor (in-memory; a fresh instance replays from 0 and the op
  /// dedup makes that a no-op — at-least-once delivery, exactly-once
  /// effect).
  int _pullCursor = 0;

  /// Replicates a locally-written note add (the local cache already holds
  /// the note; this mints + queues + pushes the sync event).
  Future<void> replicateAdd({
    required String noteId,
    required String text,
    List<String> tags = const [],
    bool sensitive = false,
  }) async {
    if (utf8.encode(text).length > maxNoteBytes) {
      throw ArgumentError.value(
        text.length,
        'text',
        'memory note exceeds the $maxNoteBytes-byte limit (E4: explicit '
            'error, never truncation)',
      );
    }
    final event = _clock.mintAdd(
      noteId: noteId,
      text: text,
      tags: tags,
      sensitive: sensitive,
    );
    _state.apply(event);
    await _mintAndPush(event);
  }

  /// Replicates a locally-deleted note (tombstone mint + queue + push).
  Future<void> replicateDelete(String noteId) async {
    final event = _clock.mintDelete(noteId: noteId);
    _state.apply(event);
    await _mintAndPush(event);
  }

  Future<void> _mintAndPush(MemorySyncEvent event) async {
    await _queue.enqueue(event);
    try {
      await _replica.push([event]);
    } on Object catch (error) {
      onDegrade?.call(
        'memory sync: ${event.kind.name} of ${event.noteId} stays queued '
        '(store unreachable or rejected): $error',
      );
      return;
    }
    await _queue.ack(event.opId);
  }

  /// One sync round: drain the offline queue, pull remote events. Never
  /// throws on a degraded backend — the outcome reports what happened.
  Future<MemorySyncOutcome> sync() async {
    final reachable = await _replica.isReachable();
    if (!reachable) {
      onDegrade?.call(
        'memory: offline — the hosted store is unreachable; writes stay '
        'in the local cache and queue (nothing is dropped)',
      );
      return const MemorySyncOutcome(offline: true, pushed: 0, pulled: 0);
    }
    final pushed = await _drain();
    final pulled = await _pull();
    _state.observeInto(_clock);
    return MemorySyncOutcome(offline: false, pushed: pushed, pulled: pulled);
  }

  /// Drains the queue in mint order; a mid-drain failure stops the drain
  /// and keeps the rest queued (the next sync retries).
  Future<int> _drain() async {
    var pushed = 0;
    for (final event in await _queue.pending()) {
      try {
        await _replica.push([event]);
      } on Object catch (error) {
        onDegrade?.call(
          'memory sync: drain stopped at ${event.noteId}, ${await _queue.count()} op(s) stay queued: $error',
        );
        break;
      }
      await _queue.ack(event.opId);
      pushed++;
    }
    return pushed;
  }

  /// Pulls pages until the end, applying each event through the merge
  /// rules and firing the local-cache callbacks for the deltas. The
  /// callbacks are awaited (gh-2607 review: a fire-and-forget remote
  /// materialization turned an I/O failure into an unhandled async
  /// exception, and [MemorySyncController.sync] reported its outcome
  /// before the cache writes completed).
  Future<int> _pull() async {
    var pulled = 0;
    while (true) {
      final page = await _replica.pull(cursor: _pullCursor);
      for (final event in page.events) {
        await _applyRemote(event);
        pulled++;
      }
      final next = page.nextCursor;
      if (next == null) break;
      _pullCursor = next;
    }
    return pulled;
  }

  /// Applies one remote event; callbacks fire only for the deltas (a
  /// re-delivered event is a no-op — exactly-once). A failed cache
  /// materialization degrades visibly like every other write path, never
  /// throws out of the sync round.
  Future<void> _applyRemote(MemorySyncEvent event) async {
    switch (event.kind) {
      case SyncOpKind.add:
        // A newer same-id add is an in-place UPDATE (memory_update), not a
        // duplicate: it must re-materialize even when the note is already
        // live. A re-delivered identical event leaves the previous opId
        // unchanged, so at-least-once delivery stays exactly-once.
        final previous = _state.liveEvent(event.noteId);
        _state.apply(event);
        final winning = _state.liveEvent(event.noteId);
        if (winning != null &&
            winning.opId == event.opId &&
            previous?.opId != event.opId) {
          try {
            await _onRemoteAdd(event);
          } on Object catch (error) {
            onDegrade?.call(
              'memory sync: remote add of ${event.noteId} failed to '
              'materialize in the local cache: $error',
            );
          }
        }
      case SyncOpKind.delete:
        final wasLive = _state.isLive(event.noteId);
        _state.apply(event);
        if (wasLive && !_state.isLive(event.noteId)) {
          try {
            await _onRemoteDelete(event.noteId, event.stamp);
          } on Object catch (error) {
            onDegrade?.call(
              'memory sync: remote delete of ${event.noteId} failed to '
              'materialize in the local cache: $error',
            );
          }
        }
    }
  }
}
