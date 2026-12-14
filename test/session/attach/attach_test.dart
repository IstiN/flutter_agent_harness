import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

void main() {
  _attachRowGroup();
  _pidProbeGroup();
  _legacyWholeFileGroup();
  group('AgentMessage.kind', () {
    test('round-trips a user-kind message', () {
      final message = AgentMessage(
        id: 'm1',
        fromId: 'app',
        toId: 'sess/main',
        text: 'hello from the app',
        sentAt: '2026-01-01T00:00:00Z',
        kind: AgentMessageKind.user,
      );
      final restored = AgentMessage.fromJson(message.toJson());
      expect(restored.kind, AgentMessageKind.user);
      expect(restored.text, 'hello from the app');
      // The kind field is serialized (it is not the default).
      expect(message.toJson()['kind'], 'user');
    });

    test('agent kind is the default and omitted from json', () {
      final message = AgentMessage(
        id: 'm2',
        fromId: 'main',
        toId: 'other/main',
        text: 'agent chat',
        sentAt: '2026-01-01T00:00:00Z',
      );
      expect(message.kind, AgentMessageKind.agent);
      // Older writers produced no `kind` — the agent default must not
      // bloat every envelope.
      expect(message.toJson().containsKey('kind'), isFalse);
      // Backward compatibility: an envelope without `kind` parses as
      // agent chat.
      final legacy = AgentMessage.fromJson({
        'id': 'm3',
        'fromId': 'main',
        'toId': 'other/main',
        'text': 'legacy',
        'sentAt': '2026-01-01T00:00:00Z',
        'hops': 0,
      });
      expect(legacy.kind, AgentMessageKind.agent);
    });
  });

  group('FileSessionPresenceStore', () {
    late MemoryExecutionEnv env;
    var clock = DateTime.utc(2026, 1, 1, 12);

    setUp(() {
      env = MemoryExecutionEnv(cwd: '/work');
      clock = DateTime.utc(2026, 1, 1, 12);
    });

    FileSessionPresenceStore store({
      Duration stale = const Duration(seconds: 15),
    }) => FileSessionPresenceStore(
      env: env,
      root: '/sessions',
      now: () => clock,
      staleAfter: stale,
    );

    test(
      'register → list shows the session live; unregister removes it',
      () async {
        final s = store();
        await s.register('session-1', pid: 42, host: 'mac');
        final live = await s.list();
        expect(live.keys, ['session-1']);
        expect(live['session-1']!.pid, 42);
        expect(live['session-1']!.host, 'mac');

        await s.unregister('session-1');
        expect(await s.list(), isEmpty);
        // Unregistering an absent session is a no-op.
        await s.unregister('session-1');
      },
    );

    test('a stale heartbeat is treated as dead (crash recovery)', () async {
      final s = store();
      await s.register('session-1');
      // Advance past the staleness window without touching.
      clock = clock.add(const Duration(seconds: 16));
      expect(await s.list(), isEmpty, reason: 'crashed process is not live');
    });

    test('touch refreshes the heartbeat within the window', () async {
      final s = store();
      await s.register('session-1');
      clock = clock.add(const Duration(seconds: 10));
      await s.touch('session-1');
      clock = clock.add(const Duration(seconds: 10));
      expect(
        await s.list(),
        isNotEmpty,
        reason: 'touch keeps the session live across the window',
      );
      // A touch for an unknown session is a no-op (no file appears).
      await s.touch('unknown');
      clock = clock.add(const Duration(seconds: 1));
      expect((await s.list()).keys, isNot(contains('unknown')));
    });

    test(
      'list over an empty root answers empty without creating files',
      () async {
        final s = store();
        expect(await s.list(), isEmpty);
      },
    );

    test(
      'a stale presence file past the cleanup grace is deleted from disk',
      () async {
        final s = store();
        await s.register('session-1');
        final file = '/sessions/.presence/session-1.json';
        expect((await env.exists(file)).valueOrNull, isTrue);
        // Advance past the cleanup grace (5 min) without touching: the
        // entry is filtered from the result AND the file is removed.
        clock = clock.add(const Duration(minutes: 5, seconds: 1));
        expect(await s.list(), isEmpty);
        expect(
          (await env.exists(file)).valueOrNull,
          isFalse,
          reason: 'dead heartbeats are garbage-collected, not just filtered',
        );
      },
    );

    test(
      'a stale-but-young presence file stays on disk within the grace',
      () async {
        final s = store();
        await s.register('session-1');
        final file = '/sessions/.presence/session-1.json';
        // Stale (past the 15s window) but inside the 5-min cleanup grace.
        clock = clock.add(const Duration(seconds: 16));
        expect(await s.list(), isEmpty);
        expect(
          (await env.exists(file)).valueOrNull,
          isTrue,
          reason: 'the grace protects a suspended process that may resume',
        );
      },
    );

    test('a live pid keeps its presence file past the grace', () async {
      final probed = <int>[];
      final s = FileSessionPresenceStore(
        env: env,
        root: '/sessions',
        now: () => clock,
        staleAfter: const Duration(seconds: 15),
        pidAlive: (pid) {
          probed.add(pid);
          return true;
        },
      );
      await s.register('session-1', pid: 4242);
      final file = '/sessions/.presence/session-1.json';
      clock = clock.add(const Duration(minutes: 30));
      expect(await s.list(), isEmpty, reason: 'stale heartbeat is not live');
      expect(
        (await env.exists(file)).valueOrNull,
        isTrue,
        reason: 'a live process may resume heartbeating — the file stays',
      );
      expect(probed, [4242]);
    });

    test('a provably dead pid removes its stale presence file', () async {
      final s = FileSessionPresenceStore(
        env: env,
        root: '/sessions',
        now: () => clock,
        pidAlive: (pid) => false,
      );
      await s.register('session-1', pid: 13);
      final file = '/sessions/.presence/session-1.json';
      // Stale (past the 15s window) but inside the cleanup grace: the pid
      // probe pronounces the process dead without waiting for the grace.
      clock = clock.add(const Duration(seconds: 16));
      expect(await s.list(), isEmpty);
      expect((await env.exists(file)).valueOrNull, isFalse);
    });

    test('an unparseable presence file ages by its mtime', () async {
      final s = store();
      (await env.createDir('/sessions/.presence')).getOrThrow();
      final torn = '/sessions/.presence/torn.json';
      (await env.writeFile(torn, '{"startedAt":')).getOrThrow();
      // Fresh mtime (inside the grace): the torn file is only filtered,
      // never deleted — the sweep cannot know how old the write is.
      env.setMtime(
        torn,
        clock.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch,
      );
      clock = clock.add(const Duration(seconds: 16));
      expect(await s.list(), isEmpty);
      expect((await env.exists(torn)).valueOrNull, isTrue);
      // Past the grace (aged by file mtime, touchedAt being unparseable):
      // swept like any other dead entry.
      env.setMtime(
        torn,
        clock.subtract(const Duration(minutes: 6)).millisecondsSinceEpoch,
      );
      expect(await s.list(), isEmpty);
      expect((await env.exists(torn)).valueOrNull, isFalse);
    });
  });

  group('FileSessionEventSource + FileSessionInputChannel', () {
    late MemoryExecutionEnv env;
    late FileMessagingRepository fabric;

    setUp(() {
      env = MemoryExecutionEnv(cwd: '/work');
      fabric = FileMessagingRepository(env: env, root: '/sessions/mail');
    });

    test('watch emits the backlog and follows appended rows', () async {
      // A session file with one user row.
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final created = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work', id: 'sess-a'),
      );
      await created.appendMessage(UserMessage.text('first question'));
      final path = (await created.getMetadata()).path;

      final source = FileSessionEventSource(
        env: env,
        resolvePath: (id) async => id == 'sess-a' ? path : null,
        // Zero interval: each poll round resolves as a microtask, so the
        // test drives the watch with pumpEventQueue instead of
        // wall-clock waits.
        pollInterval: Duration.zero,
      );
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-a').listen(events.add);
      // Backlog arrives on the first poll.
      await pumpEventQueue(times: 20);
      expect(events, hasLength(1));
      expect(events.last.appended.single.role, AttachedMessageRole.user);
      expect(events.last.appended.single.text, 'first question');

      // The owning process appends an assistant answer.
      await created.appendMessage(
        AssistantMessage(
          content: [TextContent(text: 'the answer')],
          api: 'test-api',
          provider: 'test-provider',
          model: 'test-model',
          usage: Usage.zero,
          stopReason: StopReason.stop,
          timestamp: DateTime.utc(2026),
        ),
      );
      await pumpEventQueue(times: 40);
      expect(events, hasLength(2));
      expect(events.last.appended.single.role, AttachedMessageRole.assistant);
      expect(events.last.appended.single.text, 'the answer');

      await sub.cancel();
      await source.dispose();
    });

    test('#2256: hard-cap shrink below the cursor re-anchors on record '
        'identity — kept rows are not re-emitted, new rows are not '
        'skipped', () async {
      final created = await _seedSession(env, 'sess-cap', 12);
      final path = (await created.getMetadata()).path;

      final source = _zeroPollSource(env, 'sess-cap', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-cap').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events, hasLength(1)); // backlog: m0..m11
      expect(events.last.appended, hasLength(12));

      // The owner writes 5 unseen records, then the hard-cap rewrite
      // lands inside the same poll gap: header + the newest 5 of the
      // already-delivered records + the 5 unseen ones. Indices shift;
      // identity must not.
      for (var i = 12; i < 17; i++) {
        await created.appendMessage(_numberedMessage(i));
      }
      final lines = (await env.readTextLines(path)).valueOrNull!;
      await env.writeFile(
        path,
        '${[lines.first, ...lines.sublist(8)].join('\n')}\n',
      );
      await pumpEventQueue(times: 40);

      // One re-anchor event carrying EXACTLY the 5 unseen rows — the
      // 5 kept rows are not duplicated, none of the new rows skipped
      // (today the shrink matches no branch and the viewer freezes
      // until the file regrows past the stale cursor).
      expect(events, hasLength(2));
      expect(events.last.reanchored, isTrue);
      expect(events.last.appended.map((r) => r.text), [
        'm12',
        'm13',
        'm14',
        'm15',
        'm16',
      ]);

      // The tail keeps streaming after the re-anchor.
      await created.appendMessage(_numberedMessage(17));
      await pumpEventQueue(times: 40);
      expect(events, hasLength(3));
      expect(events.last.reanchored, isFalse);
      expect(events.last.appended.single.text, 'm17');

      await sub.cancel();
      await source.dispose();
    });

    test('#2256: rotation seeding a header-only primary re-anchors the '
        'tail and streams the post-rotation records', () async {
      final created = await _seedSession(env, 'sess-rot', 10);
      final path = (await created.getMetadata()).path;

      final source = _zeroPollSource(env, 'sess-rot', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-rot').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events, hasLength(1)); // backlog: m0..m9
      expect(events.last.appended, hasLength(10));

      // Rotation: the primary is renamed away and a fresh one seeded
      // with ONLY the header (the rotate shape in session_storage).
      // A torn tail line (mid-append read) decodes to nothing and must
      // not regress the anchor — the re-anchor still fires.
      final lines = (await env.readTextLines(path)).valueOrNull!;
      await env.writeFile(path, '${lines.first}\n{"type":"mess\n');
      await pumpEventQueue(times: 40);

      // The rewrite surfaces as a transition even with nothing to show.
      expect(events, hasLength(2));
      expect(events.last.reanchored, isTrue);
      expect(events.last.appended, isEmpty);

      // Post-rotation records stream again — today total (6) never
      // passes the stale cursor (11), so the viewer stays blind
      // forever over a dead transcript.
      for (var i = 10; i < 15; i++) {
        await created.appendMessage(_numberedMessage(i));
      }
      await pumpEventQueue(times: 40);
      expect(events, hasLength(3));
      expect(events.last.reanchored, isFalse);
      expect(events.last.appended.map((r) => r.text), [
        'm10',
        'm11',
        'm12',
        'm13',
        'm14',
      ]);

      await sub.cancel();
      await source.dispose();
    });

    test('#2256: a shrink re-anchors only its own session — a sibling '
        'watch keeps streaming untouched', () async {
      final a = await _seedSession(env, 'sess-a2', 2);
      final b = await _seedSession(env, 'sess-b2', 2);
      final pathA = (await a.getMetadata()).path;
      final pathB = (await b.getMetadata()).path;

      final source = FileSessionEventSource(
        env: env,
        resolvePath: (id) => switch (id) {
          'sess-a2' => Future.value(pathA),
          'sess-b2' => Future.value(pathB),
          _ => Future.value(null),
        },
        pollInterval: Duration.zero,
      );
      final eventsA = <AttachedSessionEvent>[];
      final eventsB = <AttachedSessionEvent>[];
      final subA = source.watch('sess-a2').listen(eventsA.add);
      final subB = source.watch('sess-b2').listen(eventsB.add);
      await pumpEventQueue(times: 40);
      expect(eventsA, hasLength(1));
      expect(eventsB, hasLength(1));

      // Rewrite sess-b's primary to header-only (rotation shape); the
      // per-session cursor map must re-anchor sess-b without touching
      // sess-a's count.
      final linesB = (await env.readTextLines(pathB)).valueOrNull!;
      await env.writeFile(pathB, '${linesB.first}\n');
      await pumpEventQueue(times: 40);
      expect(eventsA, hasLength(1)); // untouched
      expect(eventsB, hasLength(2));
      expect(eventsB.last.reanchored, isTrue);
      expect(eventsB.last.appended, isEmpty);

      // sess-a keeps streaming normally afterwards.
      await a.appendMessage(_numberedMessage(2));
      await pumpEventQueue(times: 40);
      expect(eventsA, hasLength(2));
      expect(eventsA.last.appended.single.text, 'm2');
      expect(eventsB, hasLength(2));

      await subA.cancel();
      await subB.cancel();
      await source.dispose();
    });

    test('#2256: count-neutral drop+append re-anchors and emits only the '
        'unseen record', () async {
      final created = await _seedSession(env, 'sess-neutral', 4);
      final path = (await created.getMetadata()).path;
      final source = _zeroPollSource(env, 'sess-neutral', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-neutral').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events.single.appended, hasLength(4));

      // The hard-cap steady state: m4 lands and the oldest record drops in
      // the same poll gap, leaving header + four records exactly as before.
      await created.appendMessage(_numberedMessage(4));
      final lines = (await env.readTextLines(path)).valueOrNull!;
      await env.writeFile(
        path,
        '${[lines.first, ...lines.skip(2)].join('\n')}\n',
      );
      await pumpEventQueue(times: 40);

      expect(events, hasLength(2));
      expect(events.last.reanchored, isTrue);
      expect(events.last.appended.map((row) => row.text), ['m4']);
      await created.appendMessage(_numberedMessage(5));
      await pumpEventQueue(times: 40);
      expect(events, hasLength(3));
      expect(events.last.reanchored, isFalse);
      expect(events.last.appended.single.text, 'm5');
      await sub.cancel();
      await source.dispose();
    });

    test('#2256: an unresolved poll preserves cursor and anchor — no '
        're-anchor marker or full-backlog replay', () async {
      final created = await _seedSession(env, 'sess-unreadable', 5);
      final path = (await created.getMetadata()).path;
      var available = true;
      final source = FileSessionEventSource(
        env: env,
        resolvePath: (_) async => available ? path : null,
        pollInterval: Duration.zero,
      );
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-unreadable').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events.single.appended, hasLength(5));

      available = false;
      await pumpEventQueue(times: 40);
      expect(events, hasLength(1));
      available = true;
      await pumpEventQueue(times: 40);
      expect(events, hasLength(1));

      await created.appendMessage(_numberedMessage(5));
      await pumpEventQueue(times: 40);
      expect(events, hasLength(2));
      expect(events.last.reanchored, isFalse);
      expect(events.last.appended.single.text, 'm5');
      await sub.cancel();
      await source.dispose();
    });

    test('#2256: a torn baseline tail still anchors the last delivered '
        'record, so quarantine heal does not replay survivors', () async {
      final created = await _seedSession(env, 'sess-torn-base', 2);
      final path = (await created.getMetadata()).path;
      final surviving = (await env.readTextLines(path)).valueOrNull!;
      await env.writeFile(path, '${surviving.join('\n')}\n{"type":"mess\n');
      final source = _zeroPollSource(env, 'sess-torn-base', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-torn-base').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events.single.appended.map((row) => row.text), ['m0', 'm1']);

      // Open-time quarantine drops only the torn line; m0 and m1 survive.
      await env.writeFile(path, '${surviving.join('\n')}\n');
      await pumpEventQueue(times: 40);
      expect(events, hasLength(2));
      expect(events.last.reanchored, isTrue);
      expect(events.last.appended, isEmpty);
      await sub.cancel();
      await source.dispose();
    });

    test('#2256: a torn tail completed between polls is delivered once '
        'despite the unchanged line count', () async {
      final created = await _seedSession(env, 'sess-torn-complete', 2);
      final path = (await created.getMetadata()).path;
      final complete = (await env.readTextLines(path)).valueOrNull!;
      await env.writeFile(
        path,
        '${complete.take(complete.length - 1).join('\n')}\n{"type":"mess\n',
      );
      final source = _zeroPollSource(env, 'sess-torn-complete', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-torn-complete').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events.single.appended.single.text, 'm0');

      await env.writeFile(path, '${complete.join('\n')}\n');
      await pumpEventQueue(times: 40);
      // gh-2764: the byte-cursor transport classifies a torn line's
      // completion as what it is — an append — not a rewrite. The #2256
      // invariant still holds: m1 is delivered EXACTLY ONCE, no freeze.
      expect(events, hasLength(2));
      expect(events.last.appended.single.text, 'm1');
      await sub.cancel();
      await source.dispose();
    });

    test('gh-2764 (AC7): a compaction record surfaces as a visible system '
        'row instead of being filtered', () async {
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final created = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work', id: 'sess-compaction'),
      );
      await created.appendMessage(UserMessage.text('before the fold'));
      await created.appendCompaction(
        summary: 'folded the early history',
        firstKeptEntryId: 'm0',
        tokensBefore: 481783,
      );
      final path = (await created.getMetadata()).path;

      final source = FileSessionEventSource(
        env: env,
        resolvePath: (id) async => id == 'sess-compaction' ? path : null,
        pollInterval: Duration.zero,
      );
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-compaction').listen(events.add);
      await pumpEventQueue(times: 20);

      final compactionRows = [
        for (final event in events)
          ...event.appended.where(
            (row) => row.role == AttachedMessageRole.system,
          ),
      ];
      expect(
        compactionRows,
        hasLength(1),
        reason: 'the marker is not filtered',
      );
      expect(compactionRows.single.text, contains('folded the early history'));
      expect(compactionRows.single.text, contains('481783'));

      // Review digest (AC7): a compaction record with an empty summary
      // and no token statistic is still a fold — never silently hidden.
      await env.appendFile(
        path,
        '{"id":"cc-empty","parentId":"m0",'
        '"timestamp":"2026-12-14T17:00:00.000Z","type":"compaction",'
        '"summary":"","tokensBefore":0}\n',
      );
      await pumpEventQueue(times: 20);
      final emptyFoldRows = [
        for (final event in events)
          ...event.appended.where(
            (row) => row.role == AttachedMessageRole.system,
          ),
      ];
      expect(emptyFoldRows.last.text, contains('compaction'));

      await sub.cancel();
      await source.dispose();
    });

    test('gh-2764 (AC7): a compact_checkpoint surfaces with its identity '
        '(id, parent, covered count)', () async {
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final created = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work', id: 'sess-checkpoint'),
      );
      await created.appendMessage(UserMessage.text('old row'));
      final path = (await created.getMetadata()).path;
      // The structured compactor writes `compact_checkpoint` records
      // directly; seed one verbatim (identity fields pinned by the
      // incident report).
      await env.appendFile(
        path,
        '{"id":"cc-90d1dc52","parentId":"21c2635a",'
        '"timestamp":"2026-12-14T16:54:03.000Z","type":"compact_checkpoint",'
        '"firstRecordId":"m0","lastRecordId":"m429",'
        '"text":"folded 430 records",'
        '"coversRecordIds":["m0","m1","m2"],"flattenedRecordIds":[]}\n',
      );

      final source = FileSessionEventSource(
        env: env,
        resolvePath: (id) async => id == 'sess-checkpoint' ? path : null,
        pollInterval: Duration.zero,
      );
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-checkpoint').listen(events.add);
      await pumpEventQueue(times: 20);

      final checkpointRows = [
        for (final event in events)
          ...event.appended.where(
            (row) => row.role == AttachedMessageRole.system,
          ),
      ];
      expect(checkpointRows, hasLength(1));
      expect(checkpointRows.single.text, contains('cc-90d1dc52'));
      expect(checkpointRows.single.text, contains('21c2635a'));
      expect(checkpointRows.single.text, contains('through m429'));
      expect(checkpointRows.single.text, contains('3 record(s) folded'));

      await sub.cancel();
      await source.dispose();
    });

    test('gh-2764 (AC7/IT-6): steady-state polls stay bounded — appended '
        'bytes are read incrementally, never the whole file', () async {
      final env2 = _CountingReadEnv(MemoryExecutionEnv(cwd: '/work'));
      final repo = JsonlSessionRepo(fs: env2, sessionsRoot: '/sessions');
      final created = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work', id: 'sess-marathon'),
      );
      // A marathon backlog: the baseline poll reads a bounded tail, and
      // a later append must NOT re-read the whole file.
      for (var i = 0; i < 400; i++) {
        await created.appendMessage(UserMessage.text('row$i ${'x' * 200}'));
      }
      final path = (await created.getMetadata()).path;

      final source = FileSessionEventSource(
        env: env2,
        resolvePath: (id) async => id == 'sess-marathon' ? path : null,
        pollInterval: Duration.zero,
      );
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-marathon').listen(events.add);
      await pumpEventQueue(times: 20);
      final backlogCount = events.fold<int>(0, (a, e) => a + e.appended.length);

      final wholeAfterBaseline = env2.wholeFileReads;
      await created.appendMessage(UserMessage.text('one more row'));
      await pumpEventQueue(times: 40);

      expect(
        env2.wholeFileReads,
        wholeAfterBaseline,
        reason: 'no poll re-read the whole session after the baseline',
      );
      expect(
        env2.rangedReads,
        greaterThan(0),
        reason: 'appends ride ranged reads',
      );
      expect(
        events.last.appended.single.text,
        contains('one more row'),
        reason: 'the appended row is still delivered',
      );
      expect(backlogCount, greaterThan(0));

      await sub.cancel();
      await source.dispose();
    });

    test('gh-2764 (E8): an equal-size rewrite under the watch still '
        're-anchors (probe detects the content swap)', () async {
      final created = await _seedSession(env, 'sess-equal', 4);
      final path = (await created.getMetadata()).path;
      final lines = (await env.readTextLines(path)).valueOrNull!;

      final source = _zeroPollSource(env, 'sess-equal', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-equal').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events, hasLength(1)); // backlog m0..m3

      // Swap two delivered records BEFORE the last one (equal byte
      // count, equal line count — a pure in-place content swap the old
      // count-based cursor could never see).
      final swapped = [...lines.take(2), lines[3], lines[2], ...lines.skip(4)];
      await env.writeFile(path, '${swapped.join('\n')}\n');
      await pumpEventQueue(times: 40);

      final reanchors = events.where((e) => e.reanchored).toList();
      expect(reanchors, hasLength(1), reason: 'the rewrite is detected');
      // Nothing new was unseen: the swap touched only delivered rows.
      expect(reanchors.single.appended, isEmpty);

      await sub.cancel();
      await source.dispose();
    });

    test('gh-2764 (review): a transient null line-probe read keeps the '
        'state — no spurious re-anchor (equal-size idle poll)', () async {
      final created = await _seedSession(env, 'sess-hicup-line', 4);
      final path = (await created.getMetadata()).path;

      final flaky = _FlakyRangeEnv(env);
      final source = _zeroPollSource(flaky, 'sess-hicup-line', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-hicup-line').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events, hasLength(1)); // backlog m0..m3, probes armed

      // Idle session (equal size): the next probe read fails transiently.
      // The contract (file_attachment.dart, _probesIntact): "Null/short
      // reads keep the current state — a transient read failure never
      // invents a rewrite."
      flaky.failNextRangeReads = 1;
      await pumpEventQueue(times: 40);
      expect(
        events,
        hasLength(1),
        reason:
            'a null probe read keeps the state — no spurious '
            'sessionReanchorNotice',
      );

      // The hiccup poisons nothing: a real append still streams cleanly.
      await created.appendMessage(_numberedMessage(4));
      await pumpEventQueue(times: 40);
      expect(events, hasLength(2));
      expect(events.last.reanchored, isFalse);
      expect(events.last.appended.single.text, 'm4');

      await sub.cancel();
      await source.dispose();
    });

    test('gh-2764 (review): a transient null head-probe read keeps the '
        'state — no spurious re-anchor (equal-size idle poll)', () async {
      final created = await _seedSession(env, 'sess-hicup-head', 4);
      final path = (await created.getMetadata()).path;

      final flaky = _FlakyRangeEnv(env);
      final source = _zeroPollSource(flaky, 'sess-hicup-head', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-hicup-head').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events, hasLength(1)); // backlog m0..m3, both probes armed

      // Fail ONLY the head probe (one clean line-probe read passes,
      // then the head read hicups): the head arm must keep the state
      // exactly like the line arm.
      flaky.passNextRangeReads = 1;
      flaky.failNextRangeReads = 1;
      await pumpEventQueue(times: 40);
      expect(
        events,
        hasLength(1),
        reason:
            'a null head-probe read keeps the state — no spurious '
            'sessionReanchorNotice',
      );

      await created.appendMessage(_numberedMessage(4));
      await pumpEventQueue(times: 40);
      expect(events, hasLength(2));
      expect(events.last.reanchored, isFalse);
      expect(events.last.appended.single.text, 'm4');

      await sub.cancel();
      await source.dispose();
    });

    test('gh-2764 (review): a transient null probe read during an append '
        'poll keeps the cursor — the append rides the normal path', () async {
      final created = await _seedSession(env, 'sess-hicup-append', 4);
      final path = (await created.getMetadata()).path;

      final flaky = _FlakyRangeEnv(env);
      final source = _zeroPollSource(flaky, 'sess-hicup-append', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-hicup-append').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events, hasLength(1)); // backlog m0..m3

      // The owner appends; the FIRST probe read of that poll round fails
      // transiently. The append branch must keep the cursor and deliver
      // the chunk through the normal append path — never re-anchor.
      flaky.failNextRangeReads = 1;
      await created.appendMessage(_numberedMessage(4));
      await pumpEventQueue(times: 40);
      expect(
        events.last.reanchored,
        isFalse,
        reason:
            'a null probe read during an append poll keeps the '
            'cursor — the delivery is a plain append',
      );
      expect(events.last.appended.single.text, 'm4');

      await sub.cancel();
      await source.dispose();
    });

    test(
      'input channel delivers user-kind mail the CLI inbox drains',
      () async {
        final channel = FileSessionInputChannel(repository: fabric);
        await channel.send('sess-a', 'typed in the app');

        final delivered = await fabric.peek('sess-a/main');
        expect(delivered, hasLength(1));
        expect(delivered.single.kind, AgentMessageKind.user);
        expect(delivered.single.text, 'typed in the app');
        expect(delivered.single.fromId, 'Fa.app user');
        // Draining (what the CLI's steering poll does) consumes it.
        final drained = await fabric.drain('sess-a/main');
        expect(drained, hasLength(1));
        expect(await fabric.peek('sess-a/main'), isEmpty);
      },
    );
  });
}

// Coverage for attachedRowFromMessage branches (CRAP ratchet).
void _attachRowGroup() {
  group('attachedRowFromMessage', () {
    AssistantMessage assistant(List<ContentBlock> content) => AssistantMessage(
      content: content,
      api: 'test',
      provider: 'test',
      model: 'test-model',
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.utc(2026),
    );

    test('assistant with a tool call renders a tool row', () {
      final row = attachedRowFromMessage(
        assistant([const ToolCall(id: 'c1', name: 'bash', arguments: {})]),
      );
      expect(row?.role, AttachedMessageRole.tool);
      expect(row?.toolName, 'bash');
    });

    test('assistant with mixed text keeps the text', () {
      final row = attachedRowFromMessage(
        assistant([
          const ToolCall(id: 'c1', name: 'bash', arguments: {}),
          const TextContent(text: ' and text'),
        ]),
      );
      expect(row?.role, AttachedMessageRole.assistant);
      expect(row?.text, contains('and text'));
    });

    test('user with content blocks renders joined text', () {
      final row = attachedRowFromMessage(
        UserMessage(
          content: [
            const TextContent(text: 'hello '),
            const TextContent(text: 'world'),
          ],
          timestamp: DateTime.utc(2026),
        ),
      );
      expect(row?.text, 'hello world');
    });

    test('empty user content renders nothing', () {
      final row = attachedRowFromMessage(
        UserMessage(content: '', timestamp: DateTime.utc(2026)),
      );
      expect(row, isNull);
    });

    test('empty assistant content renders nothing', () {
      final row = attachedRowFromMessage(assistant(const []));
      expect(row, isNull);
    });
  });
}

/// Coverage for probePidAlive (CRAP ratchet): the `kill -0` probe through
/// the real shell — a live pid answers true, a reaped pid answers false.
void _pidProbeGroup() {
  group('probePidAlive', () {
    test('our own live pid probes true', () {
      if (!Platform.isLinux && !Platform.isMacOS) return;
      expect(probePidAlive(pid), isTrue);
    });

    test('a reaped pid probes false (definitive absence)', () {
      if (!Platform.isLinux && !Platform.isMacOS) return;
      final exited = Process.runSync('true', const []);
      expect(probePidAlive(exited.pid), isFalse);
    });
  });
}

/// The legacy whole-file transport (CRAP ratchet, gh-2764): a NON-ranged
/// env must keep the whole-file poll — web and legacy backends have no
/// `RangedReadFileSystem`, and the PR's own docstring promises them this
/// path. Baseline, append, unreadable-poll and rewrite branches.
void _legacyWholeFileGroup() {
  group('FileSessionEventSource legacy whole-file poll (non-ranged env)', () {
    late MemoryExecutionEnv env;

    setUp(() {
      env = MemoryExecutionEnv(cwd: '/work');
    });

    // No ForwardingRangedReadFs mixin: `is RangedReadFileSystem` is
    // false, so the watcher must take the whole-file branch.
    FileSessionEventSource legacySource(String id, String path) =>
        FileSessionEventSource(
          env: _LegacyWholeFileEnv(env),
          resolvePath: (sid) async => sid == id ? path : null,
          pollInterval: Duration.zero,
        );

    test('baseline and appends: backlog first, then only new rows', () async {
      final created = await _seedSession(env, 'sess-legacy', 3);
      final path = (await created.getMetadata()).path;

      final source = legacySource('sess-legacy', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-legacy').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events, hasLength(1)); // backlog: m0..m2
      expect(events.last.appended, hasLength(3));
      expect(events.last.reanchored, isFalse);

      await created.appendMessage(_numberedMessage(3));
      await pumpEventQueue(times: 40);
      expect(events, hasLength(2));
      expect(events.last.appended, hasLength(1));
      expect(events.last.appended.single.text, 'm3');
      expect(events.last.reanchored, isFalse);

      await sub.cancel();
      await source.dispose();
    });

    test(
      'an unreadable poll keeps the cursor — no re-emit on recovery',
      () async {
        final created = await _seedSession(env, 'sess-legacy-gap', 2);
        final path = (await created.getMetadata()).path;

        final source = legacySource('sess-legacy-gap', path);
        final events = <AttachedSessionEvent>[];
        final sub = source.watch('sess-legacy-gap').listen(events.add);
        await pumpEventQueue(times: 20);
        expect(events, hasLength(1));

        // The file vanishes mid-watch (rotation/seal race): the whole-file
        // poll answers null and must NOT treat that as an empty rewrite.
        final saved = (await env.readTextLines(path)).valueOrNull!;
        await env.remove(path);
        await pumpEventQueue(times: 40);
        expect(events, hasLength(1), reason: 'a null poll is not a rewrite');

        // The file is back with the same records — still no duplicate rows.
        await env.writeFile(path, '${saved.join('\n')}\n');
        await pumpEventQueue(times: 40);
        expect(events, hasLength(1));
        expect(events.last.appended, hasLength(2));

        await sub.cancel();
        await source.dispose();
      },
    );

    test('equal-size rewrite re-anchors on record identity', () async {
      final created = await _seedSession(env, 'sess-legacy-rewrite', 4);
      final path = (await created.getMetadata()).path;

      final source = legacySource('sess-legacy-rewrite', path);
      final events = <AttachedSessionEvent>[];
      final sub = source.watch('sess-legacy-rewrite').listen(events.add);
      await pumpEventQueue(times: 20);
      expect(events, hasLength(1));
      expect(events.last.appended, hasLength(4));

      // Same line count, reordered records: the line cursor is dead and
      // the last-line anchor moved — identity must re-anchor and resume
      // after the anchor wherever it now lives, not by line index.
      final lines = (await env.readTextLines(path)).valueOrNull!;
      final reordered = [
        lines.first,
        lines[1],
        lines[4],
        lines[2],
        lines[3],
      ]; // last line is now m2's record (an earlier anchor)
      await env.writeFile(path, '${reordered.join('\n')}\n');
      await pumpEventQueue(times: 40);
      expect(events.last.reanchored, isTrue);
      // Everything after the anchor's NEW position is (re)delivered —
      // r1 and r2 — never by stale line index.
      expect(events.last.appended.map((r) => r.text), ['m1', 'm2']);

      await sub.cancel();
      await source.dispose();
    });
  });
}

/// A forwarding env WITHOUT the ranged mixin: exercises the legacy
/// whole-file poll branch (`_pollWholeFile`).
final class _LegacyWholeFileEnv extends ForwardingFs {
  _LegacyWholeFileEnv(super.delegate);
}

/// A session at `/sessions/<id>` with [records] alternating user /
/// assistant rows named `m0`, `m1`, …
Future<Session> _seedSession(
  MemoryExecutionEnv env,
  String id,
  int records,
) async {
  final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
  final created = await repo.create(
    JsonlSessionCreateOptions(cwd: '/work', id: id),
  );
  for (var i = 0; i < records; i++) {
    await created.appendMessage(_numberedMessage(i));
  }
  return created;
}

/// The i-th seeded transcript record.
Message _numberedMessage(int i) => i.isEven
    ? UserMessage.text('m$i')
    : AssistantMessage(
        content: [TextContent(text: 'm$i')],
        api: 'test-api',
        provider: 'test-provider',
        model: 'test-model',
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: DateTime.utc(2026),
      );

/// A watcher on [path] whose zero poll interval lets the test drive each
/// poll round with pumpEventQueue instead of wall-clock waits.
FileSessionEventSource _zeroPollSource(
  ExecutionEnv env,
  String sessionId,
  String path,
) => FileSessionEventSource(
  env: env,
  resolvePath: (id) async => id == sessionId ? path : null,
  pollInterval: Duration.zero,
);

/// A memory env whose next [failNextRangeReads] ranged reads fail
/// transiently, optionally after [passNextRangeReads] clean reads —
/// the ranged poll must keep its cursor/anchor state instead of
/// inventing a rewrite from a read hiccup (gh-2764 review).
final class _FlakyRangeEnv extends ForwardingFs with ForwardingRangedReadFs {
  _FlakyRangeEnv(super.delegate);

  int failNextRangeReads = 0;
  int passNextRangeReads = 0;

  @override
  Future<Result<Uint8List, FileError>> readRange(
    String path,
    int start,
    int end,
  ) async {
    if (passNextRangeReads > 0) {
      passNextRangeReads--;
      return super.readRange(path, start, end);
    }
    if (failNextRangeReads > 0) {
      failNextRangeReads--;
      return Err(
        FileError(FileErrorCode.unknown, 'transient read hiccup', path: path),
      );
    }
    return super.readRange(path, start, end);
  }
}

/// A memory env that counts whole-file vs ranged reads — the gated
/// filesystem for the bounded-transport test (IT-6): a marathon history
/// must never be re-read whole per poll.
final class _CountingReadEnv extends ForwardingFs with ForwardingRangedReadFs {
  _CountingReadEnv(super.delegate);

  int wholeFileReads = 0;
  int rangedReads = 0;

  @override
  Future<Result<List<String>, FileError>> readTextLines(
    String path, {
    int? maxLines,
  }) {
    wholeFileReads++;
    return super.readTextLines(path, maxLines: maxLines);
  }

  @override
  Future<Result<Uint8List, FileError>> readRange(
    String path,
    int start,
    int end,
  ) {
    rangedReads++;
    return super.readRange(path, start, end);
  }
}
