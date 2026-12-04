@TestOn('vm')
library;

import 'package:flutter_agent_harness/src/memory/sync/memory_replica_merge.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_sync_event.dart';
import 'package:test/test.dart';

/// gh-2607 UT-*: the tombstone merge engine — per-note slot-max state
/// where a delete beats an add at an equal-or-older stamp, replayed
/// events are idempotent (at-least-once delivery → exactly-once
/// effect), and concurrent runners writing different notes both survive.
MemorySyncEvent add(
  String noteId,
  int counter,
  String runner, {
  String text = 'text',
}) => MemorySyncEvent(
  opId: '$runner@$counter:add',
  kind: SyncOpKind.add,
  noteId: noteId,
  stamp: SyncStamp(counter: counter, kind: SyncOpKind.add, runnerId: runner),
  text: text,
);

MemorySyncEvent del(String noteId, int counter, String runner) =>
    MemorySyncEvent(
      opId: '$runner@$counter:delete',
      kind: SyncOpKind.delete,
      noteId: noteId,
      stamp: SyncStamp(
        counter: counter,
        kind: SyncOpKind.delete,
        runnerId: runner,
      ),
    );

void main() {
  group('MemoryReplicaState merge rules', () {
    test('UT-merge-1: add then delete → deleted; replays cannot resurrect', () {
      final state = MemoryReplicaState();
      state.apply(add('n1', 1, 'a'));
      expect(state.isLive('n1'), isTrue);
      state.apply(del('n1', 2, 'b'));
      expect(state.isLive('n1'), isFalse);
      // At-least-once redelivery of BOTH events must be a no-op.
      state.apply(add('n1', 1, 'a'));
      state.apply(del('n1', 2, 'b'));
      expect(state.isLive('n1'), isFalse, reason: 'stale add never resurrects');
    });

    test('UT-merge-7: a colliding opId with a DIFFERENT noteId never drops '
        'the note (gh-2607 review: opId dedup must be per-note)', () {
      // Two ephemeral legs checked out the same absolute path minted the
      // same default runner id and the same Lamport counter: the store
      // can legitimately hold two events with the SAME opId but
      // DIFFERENT note ids. Both are different facts — dropping the
      // second silently breaks AC1/E2.
      final state = MemoryReplicaState();
      state.apply(add('n1', 1, 'fa-/same-cwd'));
      state.apply(add('n2', 1, 'fa-/same-cwd'));
      expect(state.isLive('n1'), isTrue);
      expect(state.isLive('n2'), isTrue, reason: 'same opId, different note');
    });

    test('UT-merge-7: a colliding opId with a DIFFERENT noteId never drops '
        'the note (gh-2607 review: opId dedup must be per-note)', () {
      // Two ephemeral legs checked out the same absolute path minted the
      // same default runner id and the same Lamport counter: the store
      // can legitimately hold two events with the SAME opId but
      // DIFFERENT note ids. Both are different facts — dropping the
      // second silently breaks AC1/E2.
      final state = MemoryReplicaState();
      state.apply(add('n1', 1, 'fa-/same-cwd'));
      state.apply(add('n2', 1, 'fa-/same-cwd'));
      expect(state.isLive('n1'), isTrue);
      expect(state.isLive('n2'), isTrue, reason: 'same opId, different note');
    });

    test(
      'UT-merge-2: delete beats an add at an EQUAL counter (any runners)',
      () {
        final state = MemoryReplicaState();
        state.apply(add('n1', 5, 'zz'));
        state.apply(del('n1', 5, 'aa'));
        expect(state.isLive('n1'), isFalse);
        final flipped = MemoryReplicaState();
        flipped.apply(del('n1', 5, 'aa'));
        flipped.apply(add('n1', 5, 'zz'));
        expect(flipped.isLive('n1'), isFalse, reason: 'order independent');
      },
    );

    test('UT-merge-3: a strictly newer same-id add re-creates (new note by '
        'construction — the id scheme never reuses ids for new facts)', () {
      final state = MemoryReplicaState();
      state.apply(del('n1', 5, 'a'));
      state.apply(add('n1', 9, 'b', text: 'the same fact, re-added'));
      expect(state.isLive('n1'), isTrue);
    });

    test(
      'UT-merge-4 (E2): concurrent runners, different notes — both live',
      () {
        final state = MemoryReplicaState();
        state.apply(add('n1', 5, 'a'));
        state.apply(add('n2', 5, 'b'));
        expect(state.isLive('n1'), isTrue);
        expect(state.isLive('n2'), isTrue);
      },
    );

    test('UT-merge-5: applying the same opId twice is one effect', () {
      final state = MemoryReplicaState();
      final e = add('n1', 1, 'a');
      state.apply(e);
      state.apply(e);
      expect(state.appliedOpIds.length, 1);
      expect(state.liveNoteIds, ['n1']);
    });

    test('UT-merge-6: merge is commutative (any arrival order converges)', () {
      final events = [
        add('n1', 1, 'a'),
        del('n1', 3, 'b'),
        add('n2', 2, 'b'),
        del('n2', 2, 'a'),
        add('n3', 7, 'c'),
      ];
      final ab = MemoryReplicaState()
        ..applyAll(events)
        ..applyAll(events.reversed);
      final ba = MemoryReplicaState()
        ..applyAll(events.reversed)
        ..applyAll(events);
      expect(ab.liveNoteIds.toSet(), ba.liveNoteIds.toSet());
      expect(ab.liveNoteIds.toSet(), {'n3'});
    });

    test('UT-merge-7 (E3): a delete merged mid-pagination keeps later stale '
        'add pages from resurrecting the id', () {
      final state = MemoryReplicaState();
      // Page 1: the tombstone lands.
      state.apply(del('n1', 4, 'a'));
      // Page 2 (later): a racing add replay arrives.
      state.apply(add('n1', 4, 'b'));
      expect(state.isLive('n1'), isFalse);
    });

    test('unknown notes read as not-live; tombstones expose their stamp', () {
      final state = MemoryReplicaState();
      expect(state.isLive('ghost'), isFalse);
      state.apply(del('n1', 4, 'a'));
      expect(
        state.tombstoneStamp('n1'),
        SyncStamp(counter: 4, kind: SyncOpKind.delete, runnerId: 'a'),
      );
      expect(state.tombstoneStamp('ghost'), isNull);
    });

    test('live adds expose their event (payload for search/list)', () {
      final state = MemoryReplicaState();
      state.apply(add('n1', 1, 'a', text: 'the fact'));
      expect(state.liveEvent('n1')?.text, 'the fact');
      expect(state.liveEvent('ghost'), isNull);
    });

    test('observe lifts the local clock past merged stamps (Lamport rule)', () {
      final clock = MemoryClock(runnerId: 'r', seed: 1);
      final state = MemoryReplicaState();
      state.apply(add('n1', 42, 'other'));
      state.observeInto(clock);
      expect(clock.tick(), 43);
    });

    test('a newer tombstone replaces an older one (both covered)', () {
      final state = MemoryReplicaState();
      state.apply(del('n1', 2, 'a'));
      state.apply(del('n1', 9, 'b'));
      expect(state.tombstoneStamp('n1')?.counter, 9);
      expect(state.isLive('n1'), isFalse);
    });

    test('merge() folds another replica state (pull path)', () {
      final a = MemoryReplicaState()..apply(add('n1', 1, 'a'));
      final b = MemoryReplicaState()
        ..apply(add('n1', 1, 'a'))
        ..apply(del('n1', 5, 'b'));
      a.merge(b);
      expect(a.isLive('n1'), isFalse);
      // The applied-op accounting is keyed by opId + noteId (gh-2607
      // review: opId alone is not globally unique across legs); the ADD
      // op id prefixes the key verbatim.
      expect(a.appliedOpIds, contains('a@1:add\u{241F}n1'));
      expect(a.appliedOpIds.any((id) => id.startsWith('b@5:delete')), isTrue);
    });

    test(
      'events() rebuilds deterministically: adds then tombstones per id',
      () {
        final state = MemoryReplicaState()
          ..apply(add('n2', 3, 'a', text: 'two'))
          ..apply(del('n1', 5, 'a'))
          ..apply(add('n1', 1, 'a', text: 'one'));
        final ids = state.events.map((e) => e.noteId).toList();
        expect(ids, ['n1', 'n1', 'n2'], reason: 'sorted note ids, add first');
        final kinds = state.events.map((e) => e.kind).toList();
        expect(kinds, [SyncOpKind.add, SyncOpKind.delete, SyncOpKind.add]);
        // The rebuilt tombstone carries a distinguishable op id and a
        // re-apply of the whole log is a no-op (idempotent state).
        final rebuilt = MemoryReplicaState()..applyAll(state.events);
        expect(rebuilt.isLive('n1'), isFalse);
        expect(rebuilt.isLive('n2'), isTrue);
      },
    );
  });
}
