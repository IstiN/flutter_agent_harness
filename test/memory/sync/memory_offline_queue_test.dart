@TestOn('vm')
library;

import 'dart:convert';

import 'package:flutter_agent_harness/src/memory/sync/memory_offline_queue.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_sync_event.dart';
import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:test/test.dart';

/// gh-2607 IT/AC4: the durable offline queue — offline writes persist as
/// one JSON file per op under `.fah/memory/sync/queue/` (name-ordered,
/// the messaging-fabric layout), never a silent drop (E1), and a
/// reconnect drains them exactly once.
MemorySyncEvent event(String opId, String noteId, int counter) =>
    MemorySyncEvent(
      opId: opId,
      kind: SyncOpKind.add,
      noteId: noteId,
      stamp: SyncStamp(counter: counter, kind: SyncOpKind.add, runnerId: 'r1'),
      text: 'queued fact $counter',
    );

void main() {
  late MemoryExecutionEnv env;
  late MemoryOfflineQueue queue;

  setUp(() async {
    env = MemoryExecutionEnv(cwd: '/work');
    queue = MemoryOfflineQueue(env: env, root: '/work/.fah/memory/sync');
  });

  group('MemoryOfflineQueue', () {
    test('AC4: enqueued ops persist durably and drain in mint order', () async {
      await queue.enqueue(event('r1@1:add', 'n1', 1));
      await queue.enqueue(event('r1@2:add', 'n2', 2));
      // A NEW queue instance over the same root sees the same pending ops
      // (durable across the reconnect boundary).
      final revived = MemoryOfflineQueue(
        env: env,
        root: '/work/.fah/memory/sync',
      );
      final pending = await revived.pending();
      expect(pending.map((e) => e.noteId), ['n1', 'n2']);
      expect(pending.map((e) => e.stamp.counter), [1, 2]);
    });

    test(
      'AC4: re-enqueueing the same opId is deduped (exactly-once)',
      () async {
        await queue.enqueue(event('r1@1:add', 'n1', 1));
        final queuedAgain = await queue.enqueue(event('r1@1:add', 'n1', 1));
        expect(queuedAgain, isFalse, reason: 'duplicate op rejected');
        expect(await queue.count(), 1);
      },
    );

    test('ack removes the op; the drain ends empty', () async {
      await queue.enqueue(event('r1@1:add', 'n1', 1));
      await queue.enqueue(event('r1@2:add', 'n2', 2));
      final pending = await queue.pending();
      await queue.ack(pending[0].opId);
      expect(await queue.count(), 1);
      final rest = await queue.pending();
      expect(rest.single.opId, 'r1@2:add');
    });

    test('queue files are readable JSON with the full event payload', () async {
      await queue.enqueue(event('r1@1:add', 'n1', 1));
      final files = await env.listDir('/work/.fah/memory/sync/queue');
      expect(files.valueOrNull, isNotNull);
      final raw = await env.readTextFile(
        '/work/.fah/memory/sync/queue/${files.valueOrNull!.first.name}',
      );
      final decoded = jsonDecode(raw.valueOrNull!) as Map<String, dynamic>;
      expect(decoded['opId'], 'r1@1:add');
      expect(decoded['noteId'], 'n1');
    });

    test(
      'an empty queue drains to nothing without touching the store',
      () async {
        expect(await queue.pending(), isEmpty);
        expect(await queue.count(), 0);
      },
    );

    test('a torn/corrupt queue file is skipped, never fatal (E1)', () async {
      await queue.enqueue(event('r1@1:add', 'n1', 1));
      // Crash mid-write: a truncated file lands in the queue dir.
      final files = await env.listDir('/work/.fah/memory/sync/queue');
      final name = files.valueOrNull!.first.name;
      await env.writeFile('/work/.fah/memory/sync/queue/$name.torn', '{"opI');
      final pending = await queue.pending();
      expect(pending.map((e) => e.noteId), [
        'n1',
      ], reason: 'the good op survives');
      expect(await queue.count(), 1);
    });
  });
}
