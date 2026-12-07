// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2668 T3/T4 — the pure [FaChatTranscriptSynchronizer] reducer:
/// snapshot initialization, O(1) id-indexed delta application, the
/// revision handshake, bounded recovery, notice-run regrouping, and the
/// secret-free diagnostics contract (UT-01..UT-05, UT-06).
library;

import 'dart:async';

import 'package:fa_ui/fa_ui.dart';
import 'package:fa_ui/src/chat/chat_message_projection.dart'
    show projectFaChatMessages;
import 'package:flutter_chat_core/flutter_chat_core.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_chat_controller.dart';

const _fixtureSecret = 'sk-live-SUPER-SECRET-TOKEN-42';

/// Lets the synchronizer's scheduled (microtask) recovery land.
Future<void> _settle() => Future<void>.delayed(Duration.zero);

FaChatMessage _msg(
  String id,
  String role,
  String content, {
  String? toolName,
  bool isError = false,
  Object? data,
}) => FaChatMessage(
  id: id,
  role: role,
  content: content,
  toolName: toolName,
  isError: isError,
  data: data,
);

List<FaChatMessage> _snapshot(int count) => [
  for (var i = 0; i < count; i++)
    if (i % 3 == 0)
      _msg('u-$i', 'user', 'user row $i')
    else if (i % 3 == 1)
      _msg('t-$i', 'tool', 'tool json row $i', toolName: 'bash')
    else
      _msg('a-$i', 'assistant', 'assistant row $i'),
];

/// Semantic transcript of a row list: (id, kind, text) triples — the
/// projection-independent view the AC3 parity checks compare.
List<(String, String, String)> semanticRows(List<Message> rows) => [
  for (final row in rows)
    switch (row) {
      TextMessage t => (t.id, 'text', t.text),
      CustomMessage c => (
        c.id,
        '${c.metadata?['role']}',
        '${c.metadata?['content']}',
      ),
      _ => (row.id, 'other', ''),
    },
];

void main() {
  group('UT-01 single-row updates after a snapshot (AC1)', () {
    test('1000-row snapshot, then repeated same-id updates', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize(_snapshot(1000), revision: 0);

      expect(sync.fullProjections, 1, reason: 'only the initial snapshot');
      expect(controller.setCalls, 1);
      expect(sync.rows, hasLength(1000));

      // One streaming assistant row updated 1000 times: the snapshot's
      // last row is whatever role the fixture gave it.
      final liveId = sync.messages.last.id!;
      for (var n = 1; n <= 1000; n++) {
        final applied = await sync.apply(
          FaChatDelta.update(
            _msg(liveId, 'assistant', 'streaming token #$n'),
            revision: n,
          ),
        );
        expect(applied, isTrue, reason: 'delta #$n must apply');
      }

      // AC1: exactly 1000 target-row updates, ZERO whole-transcript
      // projections or diffs after initialization.
      expect(sync.deltasApplied, 1000);
      expect(sync.fullProjections, 1);
      expect(sync.singleRowProjections, 1000);
      expect(controller.updateCalls, 1000);
      expect(controller.setCalls, 1, reason: 'no setMessages after init');
      expect(controller.insertCalls, 0);
      expect(controller.removeCalls, 0);
      // Byte-exact accumulated text: the final flush wins.
      final live = sync.rows.last as TextMessage;
      expect(live.text, 'streaming token #1000');
      expect(live.id, liveId);
      expect(sync.baselineRevision, 1000);
    });

    test(
      'multi-row history is untouched by another row\u2019s updates (E9)',
      () async {
        final controller = RecordingChatController();
        final sync = FaChatTranscriptSynchronizer(controller: controller);
        await sync.initialize(_snapshot(50), revision: 0);
        final liveId = sync.messages.last.id!;
        final before = List<Message>.from(sync.rows);

        for (var n = 1; n <= 20; n++) {
          await sync.apply(
            FaChatDelta.update(
              _msg(liveId, 'assistant', 'live $n'),
              revision: n,
            ),
          );
        }

        // Every unrelated row keeps its object identity — no reparse, no
        // copy, no remap of the other 49 rows.
        for (var i = 0; i < sync.rows.length - 1; i++) {
          expect(identical(sync.rows[i], before[i]), isTrue, reason: 'row $i');
          expect(sync.rows[i].id, before[i].id);
        }
        final afterTexts = [
          for (final row in sync.rows.take(49))
            row is TextMessage ? row.text : (row as CustomMessage).metadata,
        ];
        final beforeTake = [
          for (final row in before.take(49))
            row is TextMessage ? row.text : (row as CustomMessage).metadata,
        ];
        expect(afterTexts, beforeTake);
      },
    );

    test('no hidden windowing: rows track the full transcript (E16)', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize(_snapshot(300), revision: 0);
      expect(sync.rows, hasLength(300));
      for (var n = 1; n <= 30; n++) {
        await sync.apply(
          FaChatDelta.append(
            _msg('new-$n', 'assistant', 'appended $n'),
            revision: n,
          ),
        );
      }
      expect(sync.rows, hasLength(330));
      expect(sync.rows.first.id, 'u-0', reason: 'oldest row preserved');
      expect(sync.rows.last.id, 'new-30');
    });
  });

  group('UT-02 append/update/remove identity (AC2)', () {
    test(
      'append inserts exactly one tail row and preserves old objects',
      () async {
        final controller = RecordingChatController();
        final sync = FaChatTranscriptSynchronizer(controller: controller);
        await sync.initialize(_snapshot(10), revision: 0);
        final before = List<Message>.from(sync.rows);

        final applied = await sync.apply(
          FaChatDelta.append(
            _msg('tool-live', 'tool', '{"cmd":"ls"}', toolName: 'bash'),
            revision: 1,
          ),
        );

        expect(applied, isTrue);
        expect(sync.rows, hasLength(11));
        expect(controller.insertCalls, 1);
        expect(controller.ops.last, 'insert:tool-live@10');
        expect(sync.fullProjections, 1, reason: 'no whole-list projection');
        for (var i = 0; i < 10; i++) {
          expect(identical(sync.rows[i], before[i]), isTrue);
        }
      },
    );

    test('tool completion replaces its pending card by the same id', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize([
        _msg('u-1', 'user', 'go'),
        _msg('tool-1', 'tool', 'pending…', toolName: 'bash'),
      ], revision: 0);

      await sync.apply(
        FaChatDelta.update(
          _msg('tool-1', 'tool', 'done', toolName: 'bash'),
          revision: 1,
        ),
      );

      expect(sync.rows, hasLength(2), reason: 'no duplicate card');
      expect(controller.updateCalls, 1);
      expect(controller.insertCalls, 0);
      final tool = sync.rows[1] as CustomMessage;
      expect(tool.id, 'tool-1');
      expect(tool.metadata?['content'], 'done');
    });

    test(
      'failed partial response keeps content and error state (E8)',
      () async {
        final controller = RecordingChatController();
        final sync = FaChatTranscriptSynchronizer(controller: controller);
        await sync.initialize([_msg('u-1', 'user', 'hi')], revision: 0);
        await sync.apply(
          FaChatDelta.append(
            _msg('a-1', 'assistant', 'partial ans'),
            revision: 1,
          ),
        );
        await sync.apply(
          FaChatDelta.append(
            _msg('err-1', 'system', 'provider error', isError: true),
            revision: 2,
          ),
        );

        expect(sync.rows, hasLength(3));
        final partial = sync.rows[1] as TextMessage;
        expect(partial.text, 'partial ans');
        final error = sync.rows[2] as CustomMessage;
        expect(error.metadata?['isError'], isTrue);
      },
    );

    test('remove drops the row and keeps other ids stable', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize(_snapshot(6), revision: 0);

      final applied = await sync.apply(FaChatDelta.remove('t-1', revision: 1));

      expect(applied, isTrue);
      expect(sync.rows, hasLength(5));
      expect(controller.removeCalls, 1);
      expect(
        sync.rows.map((m) => m.id),
        isNot(contains('t-1')),
        reason: 'the removed id is gone',
      );
      // Stable ids: the remaining host ids never change — the original
      // transcript minus the removed row, in order.
      final expectedIds = [..._snapshot(6).map((m) => m.id!)]..remove('t-1');
      expect(sync.rows.map((m) => m.id).toList(), expectedIds);
      expect(
        sync.rows.map((m) => m.id).toSet().length,
        sync.rows.length,
        reason: 'no duplicate ids after removal',
      );
    });
  });

  group('UT-02/UT-03 notice-run regrouping (E11)', () {
    test('appending a notice merges it into the preceding run only', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize([
        _msg('u-0', 'user', 'go'),
        _msg('n-1', 'user', '<system-notice>one</system-notice>'),
      ], revision: 0);

      final headBefore = semanticRows(sync.rows);
      expect(headBefore[1].$2, 'systemNoticeGroup');
      final fullProjectionsBefore = sync.fullProjections;

      await sync.apply(
        FaChatDelta.append(
          _msg('n-2', 'user', '<system-notice>two</system-notice>'),
          revision: 1,
        ),
      );

      expect(
        sync.fullProjections,
        fullProjectionsBefore,
        reason: 'run-local recompute, never a whole-list pass',
      );
      final rows = semanticRows(sync.rows);
      expect(rows, hasLength(3));
      final group = rows[1];
      expect(group.$2, 'systemNoticeGroup');
      final head = sync.rows[1] as CustomMessage;
      final data = head.metadata?['data'] as Map<String, dynamic>;
      expect(data['systemNotices'], hasLength(2));
      // The hidden member row exists at the notice's position.
      expect(rows[2].$2, 'systemNoticeHidden');
    });

    test(
      'updating the newest live thinking row leaves the run alone',
      () async {
        final controller = RecordingChatController();
        final sync = FaChatTranscriptSynchronizer(controller: controller);
        await sync.initialize([
          _msg('u-0', 'user', 'go'),
          _msg('th-1', 'thinking', 'thinking…'),
          _msg('a-2', 'assistant', 'partial'),
        ], revision: 0);
        final before = List<Message>.from(sync.rows);

        await sync.apply(
          FaChatDelta.update(
            _msg('a-2', 'assistant', 'partial + more'),
            revision: 1,
          ),
        );

        expect(identical(sync.rows[0], before[0]), isTrue);
        expect(
          identical(sync.rows[1], before[1]),
          isTrue,
          reason: 'the thinking row is not reanimated',
        );
        final updated = sync.rows[2] as TextMessage;
        expect(updated.text, 'partial + more');
      },
    );
  });

  group('UT-03 paging and compaction batches (AC4)', () {
    test(
      'a prepending history page keeps stable ids and adds no duplicates',
      () async {
        final controller = RecordingChatController();
        final sync = FaChatTranscriptSynchronizer(controller: controller);
        await sync.initialize(_snapshot(5), revision: 0);
        final tailBefore = sync.rows.map((m) => m.id).toList();

        // "Load earlier": 20 older rows prepended, same live tail.
        final paged = [
          for (var i = 100; i < 120; i++) _msg('old-$i', 'user', 'old $i'),
          ...[for (final m in sync.messages) m],
        ];
        await sync.apply(FaChatDelta.batch(paged, revision: 1));

        expect(sync.rows, hasLength(25));
        expect(controller.setCalls, 2, reason: 'batch is one setMessages pass');
        expect(
          sync.rows.skip(20).map((m) => m.id).toList(),
          tailBefore,
          reason: 'index shifts do not change stable ids',
        );
        expect(sync.deltasApplied, 1);
      },
    );

    test('a compaction batch replaces the transcript with the host\u2019s '
        'projection (E6)', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize(_snapshot(40), revision: 0);

      final compacted = [
        _msg('summary-1', 'compaction', 'earlier work summarized'),
        _msg('a-39', 'assistant', 'assistant row 39'),
      ];
      await sync.apply(FaChatDelta.batch(compacted, revision: 1));

      expect(sync.rows, hasLength(2));
      expect(sync.messages.first.id, 'summary-1');
      expect(sync.baselineRevision, 1);
      // A stale pre-batch delta is rejected by revision.
      final stale = await sync.apply(
        FaChatDelta.update(_msg('a-39', 'assistant', 'stale'), revision: 1),
      );
      expect(stale, isTrue, reason: 'replay-dropped, not applied');
      expect((sync.rows[1] as TextMessage).text, 'assistant row 39');
    });
  });

  group('UT-04 revision handshake and recovery (AC5)', () {
    test('a replayed revision is a no-op (E2)', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize([_msg('u-1', 'user', 'hi')], revision: 1);
      final applied = await sync.apply(
        FaChatDelta.append(_msg('a-1', 'assistant', 'x'), revision: 1),
      );
      expect(applied, isTrue);
      expect(sync.rows, hasLength(1), reason: 'replay must not duplicate');
      expect(sync.deltasApplied, 0);
      expect(controller.insertCalls, 0);
    });

    test('a revision gap schedules exactly one snapshot recovery', () async {
      final controller = RecordingChatController();
      var loads = 0;
      final sync = FaChatTranscriptSynchronizer(
        controller: controller,
        loadSnapshot: () {
          loads++;
          return (
            10,
            [_msg('u-1', 'user', 'hi'), _msg('a-1', 'assistant', 'fresh')],
          );
        },
      );
      await sync.initialize([_msg('u-1', 'user', 'hi')], revision: 5);

      final applied = await sync.apply(
        FaChatDelta.append(_msg('x-1', 'assistant', 'guessed'), revision: 9),
      );
      expect(applied, isFalse, reason: 'gap -> recovery, never guess');
      await _settle();
      expect(loads, 1, reason: 'one fresh snapshot');
      expect(sync.recoveryPending, isFalse);
      expect(sync.messages.last.id, 'a-1');
      expect(sync.baselineRevision, 10);
      expect(sync.recoveries, 1);
    });

    test(
      'an unknown-id update recovers without inventing a row (E1)',
      () async {
        final controller = RecordingChatController();
        var loads = 0;
        final sync = FaChatTranscriptSynchronizer(
          controller: controller,
          loadSnapshot: () {
            loads++;
            return (2, [_msg('a-1', 'assistant', 'fresh')]);
          },
        );
        await sync.initialize([_msg('u-1', 'user', 'hi')], revision: 1);

        final applied = await sync.apply(
          FaChatDelta.update(_msg('ghost', 'assistant', '?'), revision: 2),
        );
        expect(applied, isFalse);
        expect(controller.insertCalls, 0, reason: 'never append a guess');
        await _settle();
        expect(loads, 1);
        expect(sync.messages.last.id, 'a-1');
      },
    );

    test('repeated malformed input while recovering is dropped, not '
        're-scheduled (bounded recovery)', () async {
      var loads = 0;
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(
        controller: controller,
        loadSnapshot: () {
          loads++;
          return (5, [_msg('u-1', 'user', 'hi')]);
        },
      );
      await sync.initialize([_msg('u-1', 'user', 'hi')], revision: 1);

      // Three malformed deltas in a row: only the first schedules a
      // recovery; the rest are dropped while it is pending.
      await sync.apply(
        FaChatDelta.update(_msg('ghost-1', 'assistant', '?'), revision: 2),
      );
      expect(sync.recoveryPending, isTrue);
      final second = await sync.apply(
        FaChatDelta.update(_msg('ghost-2', 'assistant', '?'), revision: 3),
      );
      final third = await sync.apply(
        FaChatDelta.remove('ghost-3', revision: 4),
      );
      expect(second, isTrue, reason: 'dropped as handled');
      expect(third, isTrue, reason: 'dropped as handled');
      expect(loads, 1, reason: 'one pending recovery, no storm');
      expect(sync.recoveries, 1);
    });

    test('a reset applies at any revision and re-baselines (E3/E4)', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize([
        _msg('u-old', 'user', 'old session'),
      ], revision: 9);

      final applied = await sync.apply(
        FaChatDelta.reset([_msg('u-new', 'user', 'new session')], revision: 0),
      );
      expect(applied, isTrue);
      expect(sync.rows.single.id, 'u-new');
      expect(sync.baselineRevision, 0);
      expect(sync.fullProjections, 2);

      // A stale PRE-RESET revision cannot repopulate: revision == the
      // reset baseline is a replay no-op under the idempotency rule.
      final stale = await sync.apply(
        FaChatDelta.append(_msg('a-old', 'assistant', 'ghost'), revision: 0),
      );
      expect(stale, isTrue);
      expect(sync.rows, hasLength(1), reason: 'no ghost rows (E4)');
    });

    test('a malformed delta without a loader still recovers from the '
        'host snapshot contract — the caller drives it', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize([_msg('u-1', 'user', 'hi')], revision: 1);
      // The pending flag is set synchronously inside apply; awaiting
      // lets the scheduled recovery (loader-less: caller-driven) clear it.
      final future = sync.apply(FaChatDelta.remove('ghost', revision: 2));
      expect(sync.recoveryPending, isTrue);
      final applied = await future;
      expect(applied, isFalse);
      expect(sync.recoveryPending, isFalse);
      // The screen's loader is required for self-service recovery; a
      // loader-less reducer surfaces the state for the caller.
      expect(() => sync.recover(), returnsNormally);
      expect(sync.recoveryPending, isFalse);
    });
  });

  group('UT-05 diagnostics carry no content (AC9)', () {
    test(
      'diagnostic events expose only op, revision, id, rows, timing',
      () async {
        final events = <FaChatDeltaDiagnostic>[];
        final controller = RecordingChatController();
        final sync = FaChatTranscriptSynchronizer(
          controller: controller,
          onDiagnostic: events.add,
        );
        await sync.initialize([
          _msg('u-1', 'user', 'body containing $_fixtureSecret'),
          _msg('a-1', 'assistant', 'reply $_fixtureSecret'),
        ], revision: 0);
        await sync.apply(
          FaChatDelta.append(
            _msg('a-2', 'assistant', 'secret $_fixtureSecret'),
            revision: 1,
          ),
        );
        await sync.apply(
          FaChatDelta.update(
            _msg('a-2', 'assistant', 'token $_fixtureSecret'),
            revision: 2,
          ),
        );
        // baseline + 1 reaches the id lookup (a later revision would be a
        // revision gap first).
        await sync.apply(FaChatDelta.remove('ghost', revision: 3));

        expect(events, isNotEmpty);
        for (final event in events) {
          final text = '$event';
          expect(
            text.contains(_fixtureSecret),
            isFalse,
            reason: 'leaked: $text',
          );
          expect(text.contains('reply'), isFalse);
          expect(text.contains('secret body'), isFalse);
          // Structure only.
          expect(event.revision, isA<int>());
          expect(event.rows, isA<int>());
          expect(event.micros, isA<int>());
        }
        expect(
          events.map((e) => e.op).toSet(),
          containsAll(['init', 'append', 'update', 'unknownId']),
        );
      },
    );

    test(
      'serialized diagnostics of a full session expose no message text',
      () async {
        final events = <FaChatDeltaDiagnostic>[];
        final controller = RecordingChatController();
        final sync = FaChatTranscriptSynchronizer(
          controller: controller,
          onDiagnostic: events.add,
        );
        await sync.initialize(_snapshot(20), revision: 0);
        for (var n = 1; n <= 10; n++) {
          await sync.apply(
            FaChatDelta.update(
              _msg('a-19', 'assistant', 'streaming $_fixtureSecret $n'),
              revision: n,
            ),
          );
        }
        final dump = events.join('\n');
        expect(dump.contains(_fixtureSecret), isFalse);
        expect(dump.contains('assistant row'), isFalse);
        expect(dump.contains('streaming'), isFalse);
      },
    );
  });

  group('UT-06 lifecycle', () {
    test('apply after dispose is ignored', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize([_msg('u-1', 'user', 'hi')], revision: 1);
      sync.dispose();
      final applied = await sync.apply(
        FaChatDelta.append(_msg('a-1', 'assistant', 'late'), revision: 2),
      );
      expect(applied, isFalse);
      expect(sync.rows, hasLength(1));
      expect(controller.insertCalls, 0);
    });

    test('recovery after dispose does not load a snapshot', () async {
      var loads = 0;
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(
        controller: controller,
        loadSnapshot: () {
          loads++;
          return (1, const <FaChatMessage>[]);
        },
      );
      await sync.initialize([_msg('u-1', 'user', 'hi')], revision: 1);
      sync.dispose();
      await sync.recover();
      expect(loads, 0);
    });
  });

  group('burst delivery applies serialized (gh-2668 review)', () {
    test('two deltas in one host turn with a suspending controller op — '
        'no spurious recovery, controller equals sync.messages', () async {
      final controller = SuspendingChatController()..suspendInserts = true;
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      await sync.initialize([_msg('u-1', 'user', 'go')], revision: 0);

      // BURST: two appends emitted in one host turn (revisions 1, 2
      // over baseline 0). The second apply must not run its revision
      // gate while the first is still suspended at its controller
      // `await` — unserialized, it reads the stale baseline (0), sees
      // revision 2 as a gap and triggers a full reload mid-burst.
      final first = sync.apply(
        FaChatDelta.append(_msg('a-2', 'assistant', 'partial'), revision: 1),
      );
      final second = sync.apply(
        FaChatDelta.append(_msg('n-3', 'user', 'hello'), revision: 2),
      );
      controller.release(); // let the suspended insert complete
      expect(await first, isTrue);
      expect(await second, isTrue);

      expect(sync.recoveries, 0, reason: 'no spurious gap inside a burst');
      expect(controller.messages.map((m) => m.id), [
        'u-1',
        'a-2',
        'n-3',
      ], reason: 'controller applied both rows in order');
      expect(sync.messages.map((m) => m.id), [
        'u-1',
        'a-2',
        'n-3',
      ], reason: 'no ghost row — controller and synchronizer agree');
      expect(sync.baselineRevision, 2, reason: 'no baseline rewind');
    });
  });

  group('projection parity inside the reducer', () {
    test('delta path rows equal the whole-list projection of the same '
        'transcript (AC3 core)', () async {
      final controller = RecordingChatController();
      final sync = FaChatTranscriptSynchronizer(controller: controller);
      final transcript = <FaChatMessage>[
        _msg('u-1', 'user', 'go'),
        _msg('th-1', 'thinking', 'thinking'),
        _msg('a-2', 'assistant', 'partial'),
        _msg('n-3', 'user', '<system-notice>hb</system-notice>'),
      ];
      await sync.initialize(List.of(transcript), revision: 0);

      await sync.apply(
        FaChatDelta.update(_msg('a-2', 'assistant', 'partial!'), revision: 1),
      );
      await sync.apply(
        FaChatDelta.append(
          _msg('n-4', 'user', '<system-notice>hb2</system-notice>'),
          revision: 2,
        ),
      );
      await sync.apply(
        FaChatDelta.append(_msg('a-5', 'assistant', 'done'), revision: 3),
      );

      final expected = projectFaChatMessages(sync.messages);
      expect(semanticRows(sync.rows), semanticRows(expected));
    });
  });
}

/// A [ChatController] whose `insertMessage` suspends across event-loop
/// turns until [release] — models a genuinely async controller op
/// (an animated wrapper, a platform-backed controller), the shape that
/// makes unserialized burst applies interleave (gh-2668 review).
class SuspendingChatController implements ChatController {
  final List<Message> _messages = [];

  @override
  List<Message> get messages => _messages;

  bool suspendInserts = false;
  final List<Completer<void>> _gates = <Completer<void>>[];

  /// Completes every pending (and future) insert — call once both
  /// burst deltas are queued in flight.
  void release() {
    suspendInserts = false;
    for (final gate in _gates) {
      gate.complete();
    }
    _gates.clear();
  }

  @override
  Future<void> insertMessage(Message message, {int? index}) async {
    if (suspendInserts) {
      final gate = Completer<void>();
      _gates.add(gate);
      await gate.future;
    }
    _messages.insert(index ?? _messages.length, message);
  }

  @override
  Future<void> setMessages(List<Message> messages) async {
    _messages
      ..clear()
      ..addAll(messages);
  }

  @override
  Future<void> insertAllMessages(List<Message> messages, {int? index}) async {
    _messages.insertAll(index ?? _messages.length, messages);
  }

  @override
  Future<void> updateMessage(Message oldMessage, Message newMessage) async {
    final index = _messages.indexWhere((m) => m.id == oldMessage.id);
    if (index >= 0) _messages[index] = newMessage;
  }

  @override
  Future<void> removeMessage(Message message) async {
    _messages.removeWhere((m) => m.id == message.id);
  }

  @override
  Stream<ChatOperation> get operationsStream => const Stream.empty();

  @override
  void dispose() {}
}
