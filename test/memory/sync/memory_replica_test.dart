@TestOn('vm')
library;

import 'dart:async';

import 'package:flutter_agent_harness/src/memory/sync/memory_replica.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_sync_event.dart';
import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

/// gh-2607: the hosted-store replica over the package's KbStorage file
/// convention — an append-only `sync/events.jsonl` replication log plus
/// materialized note entities (other tooling keeps reading the store).
MemorySyncEvent addEvent(String noteId, int counter, String runner) =>
    MemorySyncEvent(
      opId: '$runner@$counter:add',
      kind: SyncOpKind.add,
      noteId: noteId,
      stamp: SyncStamp(counter: counter, kind: SyncOpKind.add, runnerId: runner),
      text: 'fact $counter',
      tags: const ['t'],
    );

MemorySyncEvent deleteEvent(String noteId, int counter, String runner) =>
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
  late InMemoryKbStorage storage;
  late KbMemoryReplica replica;

  setUp(() async {
    storage = InMemoryKbStorage();
    await storage.initialize();
    replica = KbMemoryReplica(storage);
  });

  group('KbMemoryReplica', () {
    test('push add appends the event and materializes the note entity', () async {
      final e = addEvent('n_0001_abcd', 1, 'r1');
      await replica.push([e]);
      // The replication log carries the event (at-least-once).
      final page = await replica.pull();
      expect(page.events, [e]);
      // The materialized entity keeps the note searchable by other tools.
      final raw = storage.readEntity('note', 'n_0001_abcd');
      expect(raw, isNotNull);
      final note = KBFileParser().parseNote(raw!);
      expect(note.text, 'fact 1');
      // The package convention prefixes entity tags (#note, #source_*); the
      // USER tags must round-trip untouched.
      expect(note.tags, contains('t'));
    });

    test('push delete appends the tombstone and removes the entity', () async {
      await replica.push([addEvent('n_0001_abcd', 1, 'r1')]);
      await replica.push([deleteEvent('n_0001_abcd', 2, 'r2')]);
      final page = await replica.pull();
      expect(page.events.length, 2);
      expect(page.events[1].kind, SyncOpKind.delete);
      // The materialized copy goes away; the tombstone lives in the log.
      expect(storage.readEntity('note', 'n_0001_abcd'), isNull);
    });

    test('pull pagination: cursors never repeat or skip events', () async {
      await replica.push([
        addEvent('n1', 1, 'a'),
        addEvent('n2', 2, 'a'),
        addEvent('n3', 3, 'a'),
      ]);
      final page1 = await replica.pull(cursor: 0, pageSize: 2);
      expect(page1.events.map((e) => e.noteId), ['n1', 'n2']);
      expect(page1.nextCursor, 2);
      final page2 = await replica.pull(cursor: page1.nextCursor!, pageSize: 2);
      expect(page2.events.map((e) => e.noteId), ['n3']);
      expect(page2.nextCursor, isNull);
    });

    test('pull is replayable (at-least-once): same cursor, same events', () async {
      await replica.push([addEvent('n1', 1, 'a')]);
      final p1 = await replica.pull();
      final p2 = await replica.pull();
      expect(p1.events, p2.events);
    });

    test('corrupt log lines are skipped, never fatal', () async {
      await replica.push([addEvent('n1', 1, 'a')]);
      storage.writeFile(
        KbMemoryReplica.eventLogPath,
        '${storage.readFile(KbMemoryReplica.eventLogPath)!}\n'
        '{not json at all}\n',
      );
      await replica.push([addEvent('n2', 2, 'a')]);
      final page = await replica.pull();
      expect(page.events.map((e) => e.noteId), ['n1', 'n2']);
    });

    test('isReachable: true on a live store, false when it throws', () async {
      expect(await replica.isReachable(), isTrue);
      final broken = _ThrowingStorage();
      await broken.initialize();
      expect(await KbMemoryReplica(broken).isReachable(), isFalse);
    });
  });
}

final class _ThrowingStorage implements KbStorage {
  @override
  FutureOr<void> initialize({bool clean = false}) async {}

  @override
  FutureOr<KBContext> loadContext() => throw Exception('backend down');

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
