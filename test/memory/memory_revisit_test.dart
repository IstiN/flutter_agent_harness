@TestOn('vm')
library;

import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/memory/memory_controller.dart';
import 'package:flutter_agent_harness/src/memory/memory_revisit.dart';
import 'package:test/test.dart';

/// gh-2607 AC5/T9: the full revisit pass — one sweep over ALL notes,
/// deleting stale/superseded (solved-problem, time-bounded) notes and
/// duplicates, emitting a removal report (what and why), leaving the
/// store holding zero notes that match the stale criteria. Wired as the
/// reap pass inside /memory maintain.
void main() {
  group('MemoryRevisit engine (pure)', () {
    final durable = const MemoryRevisitNote(
      id: 'n_0001_aaaa',
      text: 'The worktree goes to ../worktrees/<branch> on this machine.',
    );
    final durable2 = const MemoryRevisitNote(
      id: 'n_0002_bbbb',
      text: 'Shared checkouts must never run two legs at once.',
    );
    final dup1 = const MemoryRevisitNote(
      id: 'n_0003_cccc',
      text: 'The worktree goes to ../worktrees/<branch> on this machine.',
    );
    final dup2 = const MemoryRevisitNote(
      id: 'n_0004_dddd',
      text: 'The worktree goes to ../worktrees/<branch> on this machine.',
    );
    final temporal1 = const MemoryRevisitNote(
      id: 'n_0005_eeee',
      text: 'Currently the flaky leg needs a manual retry, for now.',
    );
    final temporal2 = const MemoryRevisitNote(
      id: 'n_0006_ffff',
      text: 'Temporary workaround: bump the timeout until gh-9999 lands.',
    );

    test('multi-item corpus: duplicates and temporal notes are removed', () {
      final report = MemoryRevisit.revisit([
        durable,
        durable2,
        dup1,
        dup2,
        temporal1,
        temporal2,
      ]);
      expect(report.removedIds, unorderedEquals([dup1.id, dup2.id, temporal1.id, temporal2.id]));
      expect(report.keptIds, unorderedEquals([durable.id, durable2.id]));
      // Every removal carries a reason.
      for (final r in report.removals) {
        expect(r.reason, isNotEmpty);
      }
      final reasons = {
        for (final r in report.removals) r.id: r.reason,
      };
      expect(reasons[dup1.id]!.toLowerCase(), contains('duplicate'));
      expect(reasons[temporal1.id]!.toLowerCase(), contains('time-bounded'));
    });

    test('the first-seen duplicate survives (deterministic keep)', () {
      final report = MemoryRevisit.revisit([dup1, durable, dup2]);
      expect(report.keptIds, contains(dup1.id), reason: 'first by input order');
      expect(report.removedIds, [durable.id, dup2.id]);
    });

    test('an empty corpus revisits to nothing', () {
      expect(MemoryRevisit.revisit(const []).removals, isEmpty);
    });
  });

  group('MemoryController.revisit (AC5 curated corpus)', () {
    test('the pass deletes stale notes and writes the removal report',
        () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final controller = MemoryController(env: env);
      final durable = await controller.add(text: 'the durable convention fact');
      final temporal = await controller.add(
        text: 'Currently broken: use this workaround for now, retry the leg',
      );
      // A near-duplicate as the sync/migration path produces them: two
      // stores held the same fact under different ids (concurrent offline
      // adds, E6 migration) — the package's capture-time dedup never sees
      // those, so the note lands as a distinct file and revisit must
      // recognize it as the same fact.
      const dupId = 'n_9999_zzzz';
      await env.writeFile(
        '/work/.fah/memory/note/$dupId.md',
        '---\n'
        'id: "$dupId"\n'
        'type: "note"\n'
        'author: "fa-sync"\n'
        'date: "2026-12-01"\n'
        'tags: []\n'
        '---\n'
        '# Note: $dupId\n'
        '\n'
        'The durable convention fact\n',
      );

      final report = await controller.revisit();
      expect(
        report.removedIds,
        unorderedEquals([temporal.id, dupId]),
      );
      expect(report.keptIds, contains(durable.id));

      // The store holds ZERO notes matching the stale criteria afterwards.
      final remaining = (await controller.list(limit: 50)).map((e) => e.id);
      expect(remaining, [durable.id]);

      // The removal report persists (what and why).
      final reportFile = await controller.lastRevisitReport();
      expect(reportFile, isNotNull);
      expect(reportFile!, contains(temporal.id));
      expect(reportFile, contains(dupId));
      expect(reportFile, contains('time-bounded'));
      expect(reportFile, contains('duplicate'));
    });

    test('a second pass is a no-op (idempotent, nothing to rot)', () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final controller = MemoryController(env: env);
      await controller.add(text: 'Currently a temporary workaround');
      await controller.revisit();
      final second = await controller.revisit();
      expect(second.removedIds, isEmpty);
      expect(second.keptIds, isEmpty);
    });

    test('maintain() runs the revisit as the reap pass first', () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final controller = MemoryController(env: env);
      await controller.add(text: 'the durable fact stays');
      await controller.add(text: 'temporary workaround, superseded already');
      final ran = await controller.maintain();
      expect(ran, isTrue);
      final remaining = (await controller.list(limit: 50)).map((e) => e.text);
      expect(
        remaining.join(' | '),
        contains('the durable fact stays'),
      );
      expect(
        remaining.join(' | '),
        isNot(contains('superseded')),
      );
    });
  });
}
