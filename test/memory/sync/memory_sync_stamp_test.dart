@TestOn('vm')
library;

import 'dart:convert';

import 'package:flutter_agent_harness/src/memory/sync/memory_sync_event.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_sync_stamp.dart';
import 'package:test/test.dart';

/// gh-2607 UT-*: logical (Lamport) stamp ordering + sync-event model.
/// Ordering is the conflict-free deletion contract: a delete beats an add
/// at an equal-or-older stamp; a strictly newer add wins (a genuinely new
/// note); stamps carry no wall clock (E7 — clock skew is irrelevant).
void main() {
  group('SyncStamp ordering', () {
    test('a higher counter wins regardless of kind', () {
      final add3 = SyncStamp(counter: 3, kind: SyncOpKind.add, runnerId: 'a');
      final del2 = SyncStamp(
        counter: 2,
        kind: SyncOpKind.delete,
        runnerId: 'b',
      );
      expect(add3 > del2, isTrue);
      expect(del2 < add3, isTrue);
    });

    test('at an equal counter a delete beats an add', () {
      final add = SyncStamp(counter: 5, kind: SyncOpKind.add, runnerId: 'zz');
      final del = SyncStamp(
        counter: 5,
        kind: SyncOpKind.delete,
        runnerId: 'aa',
      );
      expect(del > add, isTrue, reason: 'delete beats add at equal stamp');
      expect(add < del, isTrue);
    });

    test('equal counter and kind: higher runnerId breaks the tie', () {
      final a = SyncStamp(counter: 5, kind: SyncOpKind.add, runnerId: 'a');
      final b = SyncStamp(counter: 5, kind: SyncOpKind.add, runnerId: 'b');
      expect(b > a, isTrue);
      expect(a.compareTo(b), isNegative);
      expect(b.compareTo(a), isPositive);
    });

    test('identical stamps compare equal and hash equal', () {
      final a = SyncStamp(counter: 5, kind: SyncOpKind.delete, runnerId: 'r');
      final b = SyncStamp(counter: 5, kind: SyncOpKind.delete, runnerId: 'r');
      expect(a.compareTo(b), isZero);
      expect(a, equals(b));
      expect(a.hashCode, b.hashCode);
    });

    test('stamps sort deterministically (no wall clock input)', () {
      final stamps = [
        SyncStamp(counter: 2, kind: SyncOpKind.add, runnerId: 'b'),
        SyncStamp(counter: 3, kind: SyncOpKind.delete, runnerId: 'a'),
        SyncStamp(counter: 2, kind: SyncOpKind.delete, runnerId: 'a'),
        SyncStamp(counter: 1, kind: SyncOpKind.add, runnerId: 'z'),
      ]..sort();
      expect(stamps.map((s) => s.counter), [1, 2, 2, 3]);
      // Ascending order at one counter: add first, delete last — the
      // delete is the GREATER stamp (it wins the merge).
      expect(stamps[1].kind, SyncOpKind.add);
      expect(stamps[2].kind, SyncOpKind.delete);
      expect(
        stamps[2] > stamps[1],
        isTrue,
        reason: 'delete beats add at an equal counter',
      );
    });

    test('json round-trip preserves the stamp', () {
      final stamp = SyncStamp(
        counter: 7,
        kind: SyncOpKind.delete,
        runnerId: 'r1',
      );
      final json = stamp.toJson();
      expect(json, {'counter': 7, 'kind': 'delete', 'runnerId': 'r1'});
      expect(SyncStamp.fromJson(json), stamp);
    });
  });

  group('MemoryClock (Lamport counter)', () {
    test('ticks monotonically from the seed', () {
      final clock = MemoryClock(runnerId: 'r1', seed: 10);
      expect(clock.tick(), 11);
      expect(clock.tick(), 12);
      expect(clock.counter, 12);
    });

    test('observe lifts the counter past a foreign stamp (Lamport rule)', () {
      final clock = MemoryClock(runnerId: 'r1', seed: 4);
      clock.observe(9);
      expect(clock.tick(), 10, reason: 'next tick outruns the observed stamp');
    });

    test('observe ignores older or equal counters', () {
      final clock = MemoryClock(runnerId: 'r1', seed: 4);
      clock.observe(2);
      expect(clock.counter, 4);
      clock.observe(4);
      expect(clock.counter, 4);
    });

    test('mints add events with fresh stamps and dedupable op ids', () {
      final clock = MemoryClock(runnerId: 'r1', seed: 0);
      final e1 = clock.mintAdd(
        noteId: 'n_0001_abcd',
        text: 'one',
        tags: const ['t'],
      );
      final e2 = clock.mintAdd(noteId: 'n_0002_ffff', text: 'two');
      expect(e1.stamp.counter, 1);
      expect(e2.stamp.counter, 2);
      expect(e1.opId, isNot(e2.opId));
      expect(e1.opId, contains('r1'));
    });

    test('mints delete events that outrank an equal-counter add', () {
      final clock = MemoryClock(runnerId: 'r1', seed: 3);
      final del = clock.mintDelete(noteId: 'n_0001_abcd');
      final racingAdd = SyncStamp(
        counter: 3,
        kind: SyncOpKind.add,
        runnerId: 'r2',
      );
      expect(del.stamp > racingAdd, isTrue);
    });
  });

  group('MemorySyncEvent', () {
    MemorySyncEvent event() => MemorySyncEvent(
      opId: 'r1@1:add',
      kind: SyncOpKind.add,
      noteId: 'n_0001_abcd',
      stamp: SyncStamp(counter: 1, kind: SyncOpKind.add, runnerId: 'r1'),
      text: 'note text',
      tags: const ['a', 'b'],
    );

    test('add events expose a content hash for migration dedup (E6)', () {
      final e = event();
      expect(e.contentHash, hasLength(e.contentHash.length));
      final twin = MemorySyncEvent(
        opId: 'r9@9:add',
        kind: SyncOpKind.add,
        noteId: 'n_0002_beef',
        stamp: SyncStamp(counter: 9, kind: SyncOpKind.add, runnerId: 'r9'),
        text: 'note text',
        tags: const ['a', 'b'],
      );
      expect(twin.contentHash, e.contentHash, reason: 'same content+tags');
      final other = MemorySyncEvent(
        opId: 'r9@9:add',
        kind: SyncOpKind.add,
        noteId: 'n_0002_beef',
        stamp: SyncStamp(counter: 9, kind: SyncOpKind.add, runnerId: 'r9'),
        text: 'different text',
      );
      expect(other.contentHash, isNot(e.contentHash));
    });

    test('json round-trip preserves every field', () {
      final e = event();
      final decoded = MemorySyncEvent.fromJson(
        jsonDecode(jsonEncode(e.toJson())) as Map<String, dynamic>,
      );
      expect(decoded, e);
      expect(decoded.tags, ['a', 'b']);
    });

    test('delete events carry no text payload', () {
      final clock = MemoryClock(runnerId: 'r', seed: 0);
      final del = clock.mintDelete(noteId: 'n_0001_abcd');
      expect(del.text, isNull);
      expect(del.kind, SyncOpKind.delete);
    });

    test('sensitive survives the event JSON round-trip', () {
      final clock = MemoryClock(runnerId: 'r', seed: 0);
      final e = clock.mintAdd(
        noteId: 'n_0001_abcd',
        text: 'private fact',
        sensitive: true,
      );
      final decoded = MemorySyncEvent.fromJson(e.toJson());
      expect(decoded.sensitive, isTrue);
      expect(decoded, e);
      expect(decoded.toJson()['sensitive'], isTrue);
    });

    test('equality, hashCode and toString are field-based', () {
      final e = event();
      final twin = MemorySyncEvent(
        opId: e.opId,
        kind: e.kind,
        noteId: e.noteId,
        stamp: e.stamp,
        text: e.text,
        tags: const ['a', 'b'],
      );
      expect(e, twin);
      expect(e.hashCode, twin.hashCode);
      expect('$e', 'MemorySyncEvent(r1@1:add, n_0001_abcd)');
      expect('${e.stamp}', 'r1@1:add');
      expect(e.stamp.hashCode, twin.stamp.hashCode);
      expect(e.stamp == twin.stamp, isTrue);
    });

    test('replay() echoes the dequeued event unchanged (original stamp)', () {
      final clock = MemoryClock(runnerId: 'replayer', seed: 100);
      final e = event();
      final replayed = clock.replay(e);
      expect(identical(replayed, e), isTrue);
      expect(replayed.stamp.counter, 1, reason: 'never a re-tick');
    });

    test('a corrupt queue/stamp json with an unknown kind throws', () {
      expect(
        () =>
            SyncStamp.fromJson({'counter': 1, 'kind': 'noop', 'runnerId': 'r'}),
        throwsArgumentError,
      );
      expect(
        () => MemorySyncEvent.fromJson({
          'opId': 'r@1:add',
          'kind': 'noop',
          'noteId': 'n1',
          'stamp': {'counter': 1, 'kind': 'add', 'runnerId': 'r'},
        }),
        throwsArgumentError,
      );
    });

    test('ListEquality handles nulls and unequal lengths', () {
      const eq = ListEquality();
      expect(eq.equals(null, null), isTrue);
      expect(eq.equals(null, const ['a']), isFalse);
      expect(eq.equals(const ['a'], null), isFalse);
      expect(eq.equals(const ['a'], const ['a', 'b']), isFalse);
      expect(
        eq.equals(const ['a', 'b'], List<String>.of(const ['a', 'b'])),
        isTrue,
      );
      expect(eq.equals(const ['a', 'b'], const ['b', 'a']), isFalse);
    });
  });
}
