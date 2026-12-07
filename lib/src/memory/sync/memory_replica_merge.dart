/// The merge engine for gh-2607 memory sync: per-note slot-max state
/// that converges on every replica regardless of event arrival order.
///
/// State per note id: the winning add event and the winning delete stamp.
/// Live = the add's stamp outranks the delete's (strictly — at an equal
/// counter the delete's kind rank already wins). This is the CRDT-style
/// state the ticket's ordering rule needs:
///
/// - a stale add racing a delete (equal-or-older stamp) never resurrects;
/// - at-least-once delivery is exactly-once (slot-max is idempotent, and
///   applied op ids are remembered);
/// - two runners writing different notes concurrently both survive (E2).
library;

import 'memory_sync_event.dart';

/// The merged view of a replica's events (local cache, hosted store, or
/// any intermediate merge — all three use the same rules).
final class MemoryReplicaState {
  final Map<String, MemorySyncEvent> _adds = {};
  final Map<String, SyncStamp> _deletes = {};
  final Set<String> _appliedOps = {};

  /// Applies one event. Re-applying an op is a no-op. The dedup key is
  /// opId + noteId: at-least-once redelivery of the same op is exactly
  /// once, and two events that collide on opId but carry DIFFERENT note
  /// ids (the same default identity minted on two ephemeral legs that
  /// share a checked-out path) are different facts — neither may be
  /// silently dropped.
  void apply(MemorySyncEvent event) {
    if (!_appliedOps.add('${event.opId}\u{241F}${event.noteId}')) return;
    switch (event.kind) {
      case SyncOpKind.add:
        final current = _adds[event.noteId];
        if (current == null || event.stamp > current.stamp) {
          _adds[event.noteId] = event;
        }
      case SyncOpKind.delete:
        final current = _deletes[event.noteId];
        if (current == null || event.stamp > current) {
          _deletes[event.noteId] = event.stamp;
        }
    }
  }

  /// Applies [events] in order.
  void applyAll(Iterable<MemorySyncEvent> events) {
    for (final event in events) {
      apply(event);
    }
  }

  /// Merges another replica's state into this one (the pull path).
  void merge(MemoryReplicaState other) => applyAll(other.events);

  /// Whether [noteId] is live in this view (an add outranking any delete).
  bool isLive(String noteId) {
    final add = _adds[noteId];
    if (add == null) return false;
    final tombstone = _deletes[noteId];
    return tombstone == null || add.stamp > tombstone;
  }

  /// The winning add event for [noteId], or null when not live.
  MemorySyncEvent? liveEvent(String noteId) =>
      isLive(noteId) ? _adds[noteId] : null;

  /// The winning delete stamp for [noteId], or null when never deleted.
  SyncStamp? tombstoneStamp(String noteId) => _deletes[noteId];

  /// The live note ids, sorted (stable list/search order).
  List<String> get liveNoteIds => _adds.keys.where(isLive).toList()..sort();

  /// All events applied so far (adds + deletes), in first-application
  /// order — what a fresh replica needs to converge.
  Iterable<MemorySyncEvent> get events sync* {
    // Rebuild in note-id order for determinism: adds first, then deletes.
    final ids = {..._adds.keys, ..._deletes.keys}.toList()..sort();
    for (final id in ids) {
      final add = _adds[id];
      if (add != null) yield add;
      final tombstone = _deletes[id];
      if (tombstone != null) {
        yield MemorySyncEvent(
          opId: '${tombstone.runnerId}@${tombstone.counter}:delete#$id',
          kind: SyncOpKind.delete,
          noteId: id,
          stamp: tombstone,
        );
      }
    }
  }

  /// The op identities this state has already applied (exactly-once
  /// accounting; each entry is `<opId>␟<noteId>`).
  Set<String> get appliedOpIds => Set.unmodifiable(_appliedOps);

  /// Lifts [clock] past every stamp in this state (the Lamport receive
  /// rule — the next local event outranks everything merged so far).
  void observeInto(MemoryClock clock) {
    for (final add in _adds.values) {
      clock.observe(add.stamp.counter);
    }
    for (final tombstone in _deletes.values) {
      clock.observe(tombstone.counter);
    }
  }
}
