@TestOn('vm')
library;

import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_offline_queue.dart';
import 'package:flutter_agent_harness/src/memory/sync/memory_sync_controller.dart';
import 'package:test/test.dart';

import 'fake_replica.dart';

/// gh-2607 IT-*: the sync controller over a fake hosted store — AC3
/// (add racing delete never resurrects, injected clocks), AC4 (offline
/// writes queue and drain without duplicates), E1 (no silent drop),
/// E2 (concurrent runners both survive), E4 (size limit = explicit
/// error), E5 (auth revoked → queued with a visible warning).
void main() {
  group('MemorySyncController', () {
    test('AC3: a stale add racing a delete never resurrects; the remote '
        'delete lands in the local cache', () async {
      final replica = FakeMemoryReplica();
      final a = wired(replica, runnerId: 'runner-a');
      final b = wired(replica, runnerId: 'runner-b');

      // A saves the note OFFLINE (replica reachable, but the push is
      // deferred — same code path as offline: the event is queued).
      replica.reachable = false;
      await a.controller.replicateAdd(
        noteId: 'n_0001_abcd',
        text: 'stale fact',
      );
      expect(await a.queue.count(), 1);

      // B, on the connected store, deletes the SAME note id at a stamp
      // A has not observed (injected clocks: both start at seed 0).
      replica.reachable = true;
      await b.controller.replicateDelete('n_0001_abcd');
      expect(replica.log.single.kind, SyncOpKind.delete);

      // A reconnects: its stale add drains AND the tombstone pulls —
      // the local cache must end up DELETED, never resurrected.
      await a.controller.sync();

      expect(a.aplier.deletes.map((d) => d.$1), ['n_0001_abcd']);
      expect(
        a.aplier.adds.map((e) => e.noteId),
        isNot(contains('n_0001_abcd')),
      );
      // And the convergence holds on re-sync (idempotent replay).
      await a.controller.sync();
      expect(a.aplier.deletes, hasLength(1));
      expect(a.aplier.adds, isEmpty);
    });

    test(
      'AC4/E1: offline adds queue durably and drain without duplicates',
      () async {
        final replica = FakeMemoryReplica(reachable: false);
        final w = wired(replica, runnerId: 'runner-a');
        final warnings = <String>[];
        final controller = MemorySyncController(
          replica: replica,
          queue: w.queue,
          clock: MemoryClock(runnerId: 'runner-a'),
          onRemoteAdd: (_) async {},
          onRemoteDelete: (_, _) async {},
          onDegrade: warnings.add,
        );

        await controller.replicateAdd(noteId: 'n1', text: 'fact one');
        await controller.replicateAdd(noteId: 'n2', text: 'fact two');
        // Both queued (never a silent drop), pushes attempted and failed.
        expect(await w.queue.count(), 2);
        expect(replica.pushCalls, 2);

        // Reconnect: the drain replays both, acks, and nothing duplicates.
        replica.reachable = true;
        final outcome = await controller.sync();
        expect(outcome.offline, isFalse);
        expect(outcome.pushed, 2);
        expect(replica.log.map((e) => e.noteId), ['n1', 'n2']);
        expect(await w.queue.count(), 0);
        expect(warnings, isNotEmpty);

        // A second sync pushes nothing new (exactly-once drain).
        final again = await controller.sync();
        expect(again.pushed, 0);
        expect(replica.log, hasLength(2));
      },
    );

    test(
      'E5: push failures mid-drain keep the rest queued with a warning',
      () async {
        final replica = FakeMemoryReplica(reachable: false);
        final w = wired(replica, runnerId: 'runner-a');
        final warnings = <String>[];
        final controller = MemorySyncController(
          replica: replica,
          queue: w.queue,
          clock: MemoryClock(runnerId: 'runner-a'),
          onRemoteAdd: (_) async {},
          onRemoteDelete: (_, _) async {},
          onDegrade: warnings.add,
        );
        // Offline: both adds queue (never a silent drop).
        await controller.replicateAdd(noteId: 'n1', text: 'one');
        await controller.replicateAdd(noteId: 'n2', text: 'two');
        expect(await w.queue.count(), 2);

        // The leg's auth is revoked mid-session: the reconnect drain fails.
        replica.reachable = true;
        replica.pushError = StateError('401 unauthorized');
        final outcome = await controller.sync();
        expect(outcome.pushed, 0);
        expect(await w.queue.count(), 2, reason: 'queued, not dropped');
        expect(
          warnings.join(' '),
          contains('queued'),
          reason: 'the warning must be visible, not silent',
        );

        // Auth restored → the next sync drains everything in order.
        replica.pushError = null;
        await controller.sync();
        expect(replica.log.map((e) => e.noteId), ['n1', 'n2']);
        expect(await w.queue.count(), 0);
      },
    );

    test('a failing remote callback degrades visibly — never an unhandled '
        'async exception (gh-2607 review: _applyRemote must await)', () async {
      final replica = FakeMemoryReplica();
      final warnings = <String>[];
      final controller = MemorySyncController(
        replica: replica,
        queue: MemoryOfflineQueue(
          env: MemoryExecutionEnv(cwd: '/work-cb'),
          root: '/work-cb/.fah/memory/sync',
        ),
        clock: MemoryClock(runnerId: 'runner-a'),
        // Real production callbacks do storage I/O that CAN fail: a
        // failed remote materialization must produce an onDegrade
        // breadcrumb like every other failure path, not an unhandled
        // async error that can tear the CLI zone down.
        onRemoteAdd: (_) async => throw StateError('cache write failed'),
        onRemoteDelete: (_, _) async {},
        onDegrade: warnings.add,
      );
      replica.log.add(
        MemoryClock(runnerId: 'runner-b').mintAdd(noteId: 'n1', text: 'x'),
      );
      final outcome = await controller.sync();
      expect(outcome.pulled, 1);
      expect(
        warnings.join(' '),
        contains('n1'),
        reason: 'the failed materialization is visible onDegrade',
      );
    });

    test(
      'E4: an oversized note is an explicit error, never a truncation',
      () async {
        final replica = FakeMemoryReplica();
        final w = wired(replica, runnerId: 'runner-a', maxNoteBytes: 32);
        await expectLater(
          w.controller.replicateAdd(noteId: 'n1', text: 'x' * 64),
          throwsArgumentError,
        );
        expect(await w.queue.count(), 0, reason: 'nothing queued for a reject');
        expect(replica.log, isEmpty);
      },
    );

    test(
      'E2: two runners write different notes concurrently — both live',
      () async {
        final replica = FakeMemoryReplica();
        final a = wired(replica, runnerId: 'runner-a');
        final b = wired(replica, runnerId: 'runner-b');
        await a.controller.replicateAdd(noteId: 'na', text: 'from a');
        await b.controller.replicateAdd(noteId: 'nb', text: 'from b');
        await a.controller.sync();
        await b.controller.sync();
        // Each runner pulled the other's note into its local cache exactly
        // once, and its own note was never echoed back as a remote add.
        expect(a.aplier.adds.map((e) => e.noteId), ['nb']);
        expect(b.aplier.adds.map((e) => e.noteId), ['na']);
      },
    );

    test(
      'pull pagination crosses pages; replays fire callbacks once',
      () async {
        final replica = FakeMemoryReplica(pageSize: 2);
        final w = wired(replica, runnerId: 'runner-a');
        final other = MemoryClock(runnerId: 'runner-b');
        for (var i = 1; i <= 5; i++) {
          replica.log.add(other.mintAdd(noteId: 'n$i', text: 'fact $i'));
        }
        await w.controller.sync();
        expect(w.aplier.adds, hasLength(5));
        // A fresh controller over the same store: replayed pulls re-deliver
        // everything (at-least-once), but this controller's own minted ops
        // were never on the log — so it applies nothing... except the same
        // 5 foreign adds must NOT re-fire for a runner that already has
        // them? They DO: a fresh replica state starts empty; exactly-once
        // is per-controller-instance op memory, so the replay re-applies
        // into the local cache idempotently. What must NOT happen is a
        // duplicate per event: still exactly 5 adds, each once.
        final revived = wired(replica, runnerId: 'runner-a');
        await revived.controller.sync();
        expect(revived.aplier.adds, hasLength(5));
        expect(revived.aplier.adds.map((e) => e.noteId).toSet(), hasLength(5));
      },
    );

    test(
      'Lamport receive rule: pulling a foreign stamp lifts the clock',
      () async {
        final replica = FakeMemoryReplica();
        final w = wired(replica, runnerId: 'runner-a', clockSeed: 0);
        final other = MemoryClock(runnerId: 'runner-b', seed: 7);
        replica.log.add(other.mintAdd(noteId: 'n1', text: 'ahead'));
        await w.controller.sync();
        // The next LOCAL event must outrank everything observed.
        await w.controller.replicateAdd(noteId: 'n2', text: 'mine');
        final mine = replica.log.last;
        expect(mine.stamp.counter, greaterThan(7));
        expect(mine.stamp.runnerId, 'runner-a');
      },
    );

    test(
      'a strictly newer same-id add re-creates the note after a delete',
      () async {
        final replica = FakeMemoryReplica();
        final a = wired(replica, runnerId: 'runner-a');
        final b = wired(replica, runnerId: 'runner-b');
        await a.controller.replicateAdd(noteId: 'n1', text: 'v1');
        await b.controller.sync(); // b pulls v1
        await b.controller.replicateDelete('n1'); // stamp c2: b observed c1
        // A must first OBSERVE the delete (its clock lifts past it) — only
        // then is the re-add strictly newer and genuinely new.
        await a.controller.sync();
        expect(a.aplier.deletes, hasLength(1), reason: 'v1 dropped locally');
        await a.controller.replicateAdd(noteId: 'n1', text: 'v2 re-added');
        await a.controller.sync();
        await b.controller.sync();
        expect(b.aplier.adds.last.text, 'v2 re-added');
        expect(b.aplier.deletes, isEmpty);
      },
    );
  });
}
