@TestOn('vm')
library;

import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/memory/memory_controller.dart';
import 'package:test/test.dart';

import 'sync/fake_replica.dart';

/// gh-2607 T7: the MemoryController sync seam — write-through project-scope
/// adds/deletes replicate to the hosted store (a shared fake here), a
/// connect() pulls remote deltas into the local cache (AC1 cross-runner
/// visibility, AC2 cross-runner deletion), an unreachable backend keeps
/// the tools working on the local cache with a visible «memory: offline»
/// note (REG/E1), and a size-rejected note stays local-only with a
/// degrade breadcrumb (E4 at the tool boundary).
typedef _Runner = ({MemoryExecutionEnv env, MemoryController controller});

void main() {
  late FakeMemoryReplica replica;
  final envs = <String, MemoryExecutionEnv>{};

  /// Each runner gets its OWN in-memory env + store root; the env is
  /// returned too (the controller's env IS the filesystem — a fresh
  /// MemoryExecutionEnv sees an empty store).
  _Runner runner(String id, {void Function(String)? onDegrade}) {
    final env = envs.putIfAbsent(
      id,
      () => MemoryExecutionEnv(cwd: '/work-$id'),
    );
    return (
      env: env,
      controller: MemoryController(
        env: env,
        projectRoot: '/work-$id',
        syncReplica: replica,
        syncRunnerId: id,
        onDegrade: onDegrade,
      ),
    );
  }

  setUp(() {
    replica = FakeMemoryReplica();
    envs.clear(); // fresh in-memory stores per test
  });

  group('MemoryController hosted sync', () {
    test('AC1: runner A saves → runner B finds it after connect', () async {
      final a = runner('runner-a').controller;
      final b = runner('runner-b').controller;
      await a.add(text: 'the deploy note lives in gh-2607', tags: ['deploy']);

      final found = await b.connectSync();
      expect(found, isNotNull);
      expect(found!.pulled, 1);
      final hits = await b.search('deploy note');
      expect(
        hits.map((e) => e.text),
        contains('the deploy note lives in gh-2607'),
      );
    });

    test('AC2: runner A deletes → runner B cache drops it on sync', () async {
      final a = runner('runner-a').controller;
      final bRun = runner('runner-b');
      final b = bRun.controller;
      final bEnv = bRun.env;
      final entry = await a.add(text: 'doomed durable fact');
      await b.connectSync();
      expect((await b.list(limit: 50)).map((e) => e.id), contains(entry.id));

      await a.delete(entry.id);
      final outcome = await b.connectSync();
      expect(outcome!.pulled, greaterThanOrEqualTo(1));
      final ids = (await b.list(limit: 50)).map((e) => e.id);
      expect(ids, isNot(contains(entry.id)));
      // The remote tombstone landed through the local deletion path:
      // the DELETIONS ledger records it (parity with local deletes).
      final ledger = await bEnv.readTextFile(
        '/work-runner-b/.fah/memory/DELETIONS.md',
      );
      expect(ledger.valueOrNull ?? '', contains(entry.id));
    });

    test('E2: concurrent runners, different notes — both survive', () async {
      final a = runner('runner-a').controller;
      final b = runner('runner-b').controller;
      final ea = await a.add(text: 'note from a');
      final eb = await b.add(text: 'note from b');
      await a.connectSync();
      await b.connectSync();
      final aIds = (await a.list(limit: 50)).map((e) => e.id).toSet();
      final bIds = (await b.list(limit: 50)).map((e) => e.id).toSet();
      expect(aIds, containsAll([ea.id, eb.id]));
      expect(bIds, containsAll([ea.id, eb.id]));
    });

    test(
      'REG/E1: unreachable backend → tools keep working, offline note',
      () async {
        replica.reachable = false;
        final warnings = <String>[];
        final a = runner('runner-a', onDegrade: warnings.add).controller;
        final entry = await a.add(text: 'offline fact');
        expect(entry.text, 'offline fact', reason: 'the local cache answers');
        final outcome = await a.connectSync();
        expect(outcome, isNotNull);
        expect(outcome!.offline, isTrue);
        expect(warnings.join(' '), contains('offline'));
      },
    );

    test(
      'E4: a size-rejected note stays local-only with a degrade note',
      () async {
        final warnings = <String>[];
        final a = runner('runner-a', onDegrade: warnings.add).controller;
        final entry = await a.add(text: 'x' * 96 * 1024);
        expect(entry.id, isNot('no-store'), reason: 'stored locally');
        expect(
          warnings.join(' '),
          contains('rejected'),
          reason: 'sync rejection surfaces, silently dropping nothing',
        );
        // The oversized note never reaches the hosted store.
        final outcome = await a.connectSync();
        expect(outcome!.pushed, 0);
        expect(replica.log.where((e) => e.noteId == entry.id), isEmpty);
      },
    );

    test(
      'a controller without a replica is plain local memory (REG)',
      () async {
        final env = MemoryExecutionEnv(cwd: '/work-solo');
        final solo = MemoryController(env: env, projectRoot: '/work-solo');
        final entry = await solo.add(text: 'solo fact');
        expect(entry.text, 'solo fact');
        expect(await solo.connectSync(), isNull);
        await solo.delete(entry.id);
        expect(await solo.list(limit: 10), isEmpty);
      },
    );

    test('AC1/E2 regression: two default-identity runners on the SAME '
        'project root never mint colliding op ids (gh-2607 review)', () async {
      // Two ephemeral legs: same checked-out absolute path (GH runners
      // share it), NO explicit runner id — the old default minted
      // fa-<root>@1:add on BOTH legs, and the merge engine silently
      // dropped the second event.
      final envA = MemoryExecutionEnv(cwd: '/work-same');
      final a = MemoryController(
        env: envA,
        projectRoot: '/work-same',
        syncReplica: replica,
      );
      final envB = MemoryExecutionEnv(cwd: '/work-same');
      final b = MemoryController(
        env: envB,
        projectRoot: '/work-same',
        syncReplica: replica,
      );
      await a.add(text: 'note from leg A');
      await b.add(text: 'note from leg B');

      await b.connectSync();
      final texts = (await b.list(limit: 50)).map((e) => e.text);
      expect(
        texts,
        containsAll(['note from leg A', 'note from leg B']),
        reason: 'the colliding opId must never drop leg A\'s note',
      );
    });

    test(
      'the machine-unique default runner id surfaces in a degrade note',
      () async {
        final warnings = <String>[];
        final env = MemoryExecutionEnv(cwd: '/work-same');
        final c = MemoryController(
          env: env,
          projectRoot: '/work-same',
          syncReplica: replica,
          onDegrade: warnings.add,
        );
        await c.add(text: 'one fact');
        await c.connectSync();
        expect(
          warnings.join(' '),
          contains('runner id'),
          reason: 'the fallback identity is visible, not silent',
        );
      },
    );
  });

  test('AC8: in-place update syncs under the same note id', () async {
    final a = runner('runner-a').controller;
    final b = runner('runner-b').controller;
    final entry = await a.add(text: 'old deploy fact', tags: ['deploy']);
    final updated = await a.update(
      entry.id,
      text: 'new deploy fact',
      tags: ['deploy', 'sensitive'],
    );
    expect(updated!.id, entry.id);

    await b.connectSync();
    final seen = (await b.list(limit: 50)).singleWhere((e) => e.id == entry.id);
    expect(seen.text, 'new deploy fact');
    expect(seen.tags, containsAll(['deploy', 'sensitive']));
    expect(replica.log.where((e) => e.noteId == entry.id), isNotEmpty);
  });

  test('AC: sensitive marking reaches another runner', () async {
    final a = runner('runner-a').controller;
    final b = runner('runner-b').controller;
    final entry = await a.add(text: 'private phone fact', sensitive: true);
    await b.connectSync();

    final seen = (await b.list(limit: 50)).singleWhere((e) => e.id == entry.id);
    expect(seen.sensitive, isTrue);
    await b.update(entry.id, sensitive: false);
    expect((await b.list(limit: 50)).single.sensitive, isFalse);
  });

  test('AC: merge syncs the kept union and every dropped tombstone', () async {
    final a = runner('runner-a').controller;
    final bRun = runner('runner-b');
    final b = bRun.controller;
    final keep = await a.add(text: 'keep tyre fact', tags: ['keep']);
    final drop = await a.add(text: 'drop tyre fact', tags: ['drop']);
    await b.connectSync();

    final merged = await a.merge(keep.id, [drop.id]);
    expect(merged!.entry.tags, containsAll(['keep', 'drop']));
    expect(merged.removedIds, [drop.id]);

    await b.connectSync();
    final remaining = await b.list(limit: 50);
    expect(remaining.map((e) => e.id), contains(keep.id));
    expect(remaining.map((e) => e.id), isNot(contains(drop.id)));
    final kept = remaining.singleWhere((e) => e.id == keep.id);
    expect(kept.tags, containsAll(['keep', 'drop']));
    final ledger = await bRun.env.readTextFile(
      '/work-runner-b/.fah/memory/DELETIONS.md',
    );
    expect(ledger.valueOrNull ?? '', contains(drop.id));
  });

  test('AC8: delete-by-text syncs one tombstone per removed id', () async {
    final a = runner('runner-a').controller;
    final bRun = runner('runner-b');
    final b = bRun.controller;
    final bEnv = bRun.env;
    final entry = await a.add(text: 'forget the old address exactly');
    await b.connectSync();

    final deleted = await a.deleteByText('forget the old address exactly');
    expect(deleted!.ids, contains(entry.id));

    await b.connectSync();
    final ids = (await b.list(limit: 50)).map((e) => e.id);
    expect(ids, isNot(contains(entry.id)));
    final ledger = await bEnv.readTextFile(
      '/work-runner-b/.fah/memory/DELETIONS.md',
    );
    expect(ledger.valueOrNull ?? '', contains(entry.id));
  });
}
