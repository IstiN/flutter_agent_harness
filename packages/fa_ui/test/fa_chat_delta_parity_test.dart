// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2668 REG-01 (AC3) — seeded randomized parity: the incremental delta
/// path and the legacy whole-snapshot path produce the SAME visible
/// semantic transcript for arbitrary mixes of append, update, remove,
/// steering-style appends, tool completion, cancellation, notice
/// grouping, paging/compaction batches, resets, replays, and revision
/// gaps with recovery.
library;

import 'dart:math';

import 'package:fa_ui/fa_ui.dart';
import 'package:fa_ui/src/chat/chat_message_projection.dart'
    show projectFaChatMessages;
import 'package:flutter_chat_core/flutter_chat_core.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_chat_controller.dart';

/// Semantic transcript of a row list: (id, kind, text) triples.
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

FaChatMessage _row(String id, String role, String content, {int depth = 0}) =>
    FaChatMessage(id: id, role: role, content: content, data: depth);

/// One randomized parity run over [seed].
Future<void> _runScript(int seed, int steps) async {
  final random = Random(seed);
  final model = <FaChatMessage>[
    _row('u-0', 'user', 'start'),
    _row('th-1', 'thinking', 'thinking...'),
    _row('a-2', 'assistant', 'partial'),
    _row('n-3', 'user', '<system-notice>hb one</system-notice>'),
    _row('e-4', 'assistant', '   '),
    _row('n-5', 'user', '<system-notice>hb two</system-notice>'),
    _row('t-6', 'tool', '{"tool":"bash","args":["pending"]}', depth: 6),
  ];
  var revision = 0;
  var ids = 7;
  final controller = RecordingChatController();
  final sync = FaChatTranscriptSynchronizer(
    controller: controller,
    loadSnapshot: () => (revision, List<FaChatMessage>.of(model)),
  );
  await sync.initialize(List<FaChatMessage>.of(model), revision: revision);

  void check(int step, String op) {
    expect(
      semanticRows(sync.rowsView),
      semanticRows(projectFaChatMessages(model)),
      reason: 'seed $seed step $step ($op): delta path diverged',
    );
    expect(
      controller.messages.map((m) => m.id).toList(),
      sync.rowsView.map((m) => m.id).toList(),
      reason: 'seed $seed step $step ($op): controller out of sync',
    );
    // No hidden windowing (E16): full transcript always present.
    expect(sync.rowsView, hasLength(model.length));
  }

  FaChatDelta? lastDelta;

  for (var step = 1; step <= steps; step++) {
    final op = random.nextInt(10);
    revision++;
    var opName = 'noop';
    switch (op) {
      case 0 || 1 || 2: // append (prompt / tool card / steering / notice)
        final roll = random.nextInt(5);
        final row = switch (roll) {
          0 => _row('x-${ids++}', 'user', 'prompt $step'),
          1 => _row('x-${ids++}', 'tool', '{"tool":"bash","args":[$step]}'),
          2 => _row('x-${ids++}', 'assistant', 'streaming $step'),
          3 => _row(
            'x-${ids++}',
            'user',
            '<system-notice>hb $step</system-notice>',
          ),
          _ => _row('x-${ids++}', 'thinking', 'turn $step thinking'),
        };
        model.add(row);
        lastDelta = FaChatDelta.append(row, revision: revision);
        opName = 'append';
      case 3 || 4 || 5: // in-place update (streaming / completion / cancel)
        if (model.isEmpty) continue;
        final target = model[random.nextInt(model.length)];
        final roll = random.nextInt(4);
        final replacement = FaChatMessage(
          id: target.id,
          role: target.role,
          content: switch (roll) {
            0 => '${target.content} +$step', // streaming growth
            1 => 'done $step', // completion flush
            2 => '', // empty aborted turn
            _ => 'failed at $step', // cancellation/error text
          },
          isError: roll == 3,
          toolName: target.toolName,
          data: target.data,
        );
        model[model.indexOf(target)] = replacement;
        lastDelta = FaChatDelta.update(replacement, revision: revision);
        opName = 'update';
      case 6: // remove
        if (model.isEmpty) continue;
        final target = model[random.nextInt(model.length)];
        model.remove(target);
        lastDelta = FaChatDelta.remove(target.id!, revision: revision);
        opName = 'remove';
      case 7: // batch — older-history paging prepend (stable ids)
        revision++;
        final page = [
          for (var i = 0; i < 3; i++)
            _row('old-$ids-${i}_$step', 'user', 'old $i'),
        ];
        ids += 1;
        model.insertAll(0, page);
        lastDelta = FaChatDelta.batch(
          List<FaChatMessage>.of(model),
          revision: revision,
        );
        opName = 'batch-prepend';
      case 8: // batch — compaction projection
        final keep = model.length > 3 ? model.sublist(model.length - 3) : model;
        model
          ..clear()
          ..addAll([
            _row('sum-$step', 'compaction', 'summarized at step $step'),
            ...keep,
          ]);
        lastDelta = FaChatDelta.batch(
          List<FaChatMessage>.of(model),
          revision: revision,
        );
        opName = 'batch-compact';
      case 9: // reset — new session
        model
          ..clear()
          ..addAll([
            _row('r-$step-a', 'user', 'new session $step'),
            _row('r-$step-b', 'assistant', 'welcome $step'),
          ]);
        lastDelta = FaChatDelta.reset(
          List<FaChatMessage>.of(model),
          revision: revision,
        );
        opName = 'reset';
    }

    final applied = await sync.apply(lastDelta!);
    if (!applied) {
      // A recovery was scheduled (only reachable via deliberate gaps in
      // the replay case below) — let the microtask land, then re-check.
      await Future<void>.delayed(Duration.zero);
    }
    check(step, opName);

    // Every 5th step: replay the last delta — idempotent by revision,
    // must never duplicate a row or change the transcript.
    if (step % 5 == 0) {
      final replayed = await sync.apply(lastDelta);
      expect(replayed, isTrue, reason: 'replays are handled, never applied');
      check(step, 'replay of $opName');
    }

    // Every 7th step: a revision gap — the reducer must recover through
    // the snapshot loader and realign with the model (E2).
    if (step % 7 == 0) {
      revision += 5; // gap
      final probe = _row('probe-$step', 'assistant', 'never applied');
      final gapped = await sync.apply(
        FaChatDelta.append(probe, revision: revision),
      );
      expect(gapped, isFalse, reason: 'a gap schedules recovery');
      await Future<void>.delayed(Duration.zero);
      check(step, 'gap recovery');
      // The probe never landed: the fresh snapshot superseded it.
      expect(sync.messages.where((m) => m.id == probe.id), isEmpty);
    }
  }
}

void main() {
  test('REG-01: delta path == snapshot path across seeded randomized '
      'scripts (AC3)', () async {
    for (final seed in List.generate(20, (i) => i + 1)) {
      await _runScript(seed, 60);
    }
  });

  test('REG-01b: notice runs regroup identically through both paths '
      'under targeted boundary churn', () async {
    final model = <FaChatMessage>[
      _row('u-0', 'user', 'go'),
      _row('n-1', 'user', '<system-notice>one</system-notice>'),
      _row('e-2', 'assistant', '  '),
      _row('n-3', 'user', '<system-notice>two</system-notice>'),
    ];
    final controller = RecordingChatController();
    final sync = FaChatTranscriptSynchronizer(controller: controller);
    await sync.initialize(List<FaChatMessage>.of(model), revision: 0);

    // The empty assistant turns non-empty: the run splits — the second
    // notice becomes its own group head in BOTH paths.
    final fill = FaChatMessage(id: 'e-2', role: 'assistant', content: 'hi');
    model[2] = fill;
    await sync.apply(FaChatDelta.update(fill, revision: 1));
    expect(
      semanticRows(sync.rowsView),
      semanticRows(projectFaChatMessages(model)),
    );

    // Back to empty: the run merges again — both paths agree.
    final empty = FaChatMessage(id: 'e-2', role: 'assistant', content: ' ');
    model[2] = empty;
    await sync.apply(FaChatDelta.update(empty, revision: 2));
    expect(
      semanticRows(sync.rowsView),
      semanticRows(projectFaChatMessages(model)),
    );

    // Remove the middle notice: the remaining run regroups — both agree.
    model.removeWhere((m) => m.id == 'n-3');
    await sync.apply(FaChatDelta.remove('n-3', revision: 3));
    expect(
      semanticRows(sync.rowsView),
      semanticRows(projectFaChatMessages(model)),
    );
    expect(controller.messages.map((m) => m.id), model.map((m) => m.id));
  });
}
