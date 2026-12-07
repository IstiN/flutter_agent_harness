// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_chat_service.dart';

/// gh-2651: the chat message list keeps the full visible history while a
/// run streams — older user/assistant/tool messages never disappear from
/// the list during or after streaming, and the rendered list matches the
/// host transcript exactly once the run completes.
///
/// The backend here is contract-honest: [FaChatService.messages] only
/// grows during a run (live rows append; streaming content mutates the
/// live bubble in place, exactly like AgentService's
/// `currentAssistantMessage` lifecycle). The screen must render every
/// prior row across the whole stream.
void main() {
  testWidgets('AC1/AC4: a 30-message history survives a full streaming run '
      '— every history row stays in the tree, no frame ever drops below '
      'the pre-stream count', (tester) async {
    final service = _StreamingHistoryService(30);
    // The run appends 32 rows on top of the history (thinking, streaming
    // reply, 10 tool-tile pairs, 10 per-turn replies) — size the viewport
    // for the FINAL transcript so every row stays built throughout.
    await _pump(tester, service, capacity: 62);

    final preStreamCount = _tileCount(tester);
    expect(
      preStreamCount,
      30,
      reason:
          'the tall viewport renders the whole '
          'history; every history row is in the tree before the stream',
    );
    _expectHistory(tester, 30, 'before the stream');

    // Frame-by-frame list item counts during the stream: the count never
    // drops below the pre-stream count and no history row ever leaves
    // the tree (AC4's "no flash to empty" included).
    final counts = <int>[];
    void record(String at) {
      counts.add(_tileCount(tester));
      expect(
        _tileCount(tester),
        greaterThanOrEqualTo(preStreamCount),
        reason: 'a stream frame blanked/dropped rows at $at: $counts',
      );
      _expectHistory(tester, 30, 'mid-stream at $at');
    }

    // The run: thinking, a streamed assistant reply, 10 tool calls, and
    // a per-turn assistant row — one recorded frame per chunk.
    await _step(tester, () {
      service
        ..streaming = true
        ..thinking(1);
    });
    record('stream start');
    await _step(tester, () => service.thinking(2));
    record('thinking delta');
    await _step(tester, () => service.assistantDelta('answer '));
    record('assistant delta');
    await _step(tester, () => service.finalizeAssistant('answer done'));
    record('finalize');
    for (var t = 0; t < 10; t++) {
      await _step(tester, () => service.toolCall('bash $t', 'ok $t'));
      record('tool $t');
      await _step(tester, () {
        service
          ..streaming = true
          ..assistantDelta('text $t ')
          ..finalizeAssistant('text $t done');
      });
      record('turn $t');
    }
    await _step(tester, () => service.endRun());
    record('stream end');

    // AC2: after the stream the list shows the full ordered history plus
    // exactly the run rows — no dropped middle entries, no duplication.
    expect(
      _tileCount(tester),
      service.rows.length,
      reason: 'every transcript row renders exactly once after the run',
    );
    _expectHistory(tester, 30, 'after the run');
    expect(
      find.text('answer done'),
      findsOneWidget,
      reason: 'the streamed message renders exactly once',
    );
  });

  testWidgets('AC4 at the ticket scale: a 100+-message history survives a '
      'streaming run — frame-by-frame counts never drop, no row leaves '
      'the tree', (tester) async {
    final service = _StreamingHistoryService(100);
    // Final transcript: 100 history + thinking + streaming reply + 5
    // tool-tile pairs + 5 per-turn replies = 116 rows.
    await _pump(tester, service, capacity: 116);

    final preStreamCount = _tileCount(tester);
    expect(
      preStreamCount,
      100,
      reason:
          'the viewport renders the whole '
          '100-row history before the stream',
    );
    _expectHistory(tester, 100, 'before the stream');

    final counts = <int>[];
    void record(String at) {
      counts.add(_tileCount(tester));
      expect(
        _tileCount(tester),
        greaterThanOrEqualTo(preStreamCount),
        reason: 'a stream frame blanked/dropped rows at $at: $counts',
      );
      _expectHistory(tester, 100, 'mid-stream at $at');
    }

    await _step(tester, () {
      service
        ..streaming = true
        ..thinking(1);
    });
    record('stream start');
    for (var t = 0; t < 5; t++) {
      await _step(tester, () => service.toolCall('bash $t', 'ok $t'));
      record('tool $t');
      await _step(tester, () {
        service
          ..streaming = true
          ..assistantDelta('turn $t ')
          ..finalizeAssistant('turn $t done');
      });
      record('turn $t');
    }
    await _step(tester, () => service.endRun());
    record('stream end');

    expect(
      _tileCount(tester),
      service.rows.length,
      reason: 'every transcript row renders exactly once after the run',
    );
    _expectHistory(tester, 100, 'after the run');
  });

  testWidgets('AC2: the rendered list matches the transcript order '
      '(newest first) after a run with 10+ tool calls', (tester) async {
    final service = _StreamingHistoryService(30);
    await _pump(tester, service, capacity: 67);
    await _runToolStorm(tester, service, 12);

    final rendered = tester
        .widgetList<ChatMessageTile>(find.byType(ChatMessageTile))
        .toList();
    expect(rendered, hasLength(service.rows.length));
    // The reversed list renders newest first.
    expect(
      rendered.first.message.content,
      service.rows.last.content,
      reason: 'the newest transcript row renders at the top',
    );
    expect(
      rendered.last.message.content,
      'm0',
      reason: 'the oldest history row stays at the bottom',
    );
    final contents = rendered.map((t) => t.message.content).toList();
    expect(
      contents.toSet().length,
      contents.length,
      reason:
          'no duplicated rows (the streamed message must not render '
          'twice)',
    );
  });

  testWidgets('E2: a steering message during an active run keeps history '
      'ordered, no duplicate of the steering prompt', (tester) async {
    final service = _StreamingHistoryService(30);
    await _pump(tester, service, capacity: 34);
    await _step(tester, () {
      service
        ..streaming = true
        ..assistantDelta('working ');
    });

    await _step(tester, () {
      service
        ..steer('focus the red test')
        ..assistantDelta('more ');
    });
    expect(find.text('focus the red test'), findsOneWidget);
    _expectHistory(tester, 30, 'after the steering message');

    await _step(tester, () {
      service
        ..finalizeAssistant('working more done')
        ..endRun();
    });
    expect(
      find.text('focus the red test'),
      findsOneWidget,
      reason: 'the steering prompt renders exactly once, in order',
    );
    final rendered = tester
        .widgetList<ChatMessageTile>(find.byType(ChatMessageTile))
        .toList();
    expect(rendered, hasLength(service.rows.length));
    expect(
      rendered.reversed.map((t) => t.message.content).toList(),
      service.rows.map((r) => r.content).toList(),
      reason: 'the rendered order matches the transcript order',
    );
  });

  testWidgets('E3: a failed/cancelled stream keeps the partial assistant '
      'message and the prior history', (tester) async {
    final service = _StreamingHistoryService(30);
    await _pump(tester, service, capacity: 33);
    await _step(tester, () {
      service
        ..streaming = true
        ..assistantDelta('partial reply that ');
    });

    // The run fails: streaming flips off, the error surfaces, and the
    // partial assistant message stays.
    await _step(tester, () {
      service
        ..streaming = false
        ..errorText = 'provider error: connection reset'
        ..notifyListeners();
    });

    expect(
      find.textContaining('partial reply that'),
      findsOneWidget,
      reason: 'the partial assistant message stays in the list',
    );
    expect(
      find.textContaining('connection reset'),
      findsOneWidget,
      reason: 'the failure surfaces',
    );
    _expectHistory(tester, 30, 'after the failed stream');
  });
}

/// A contract-honest streaming backend: a fixed history followed by run
/// rows appended live (thinking, streaming assistant, tool tiles) with
/// in-place content mutation per delta — the AgentService lifecycle.
class _StreamingHistoryService extends FakeChatService {
  final List<FaChatMessage> rows;
  bool streaming = false;
  String? errorText;

  /// Live streaming rows (mirrors AgentService's
  /// currentAssistantMessage/currentThinkingMessage lifecycle: only the
  /// live bubble mutates in place; history rows never do).
  FaChatMessage? currentAssistant;
  FaChatMessage? currentThinking;

  _StreamingHistoryService(int history)
    : rows = [
        for (var i = 0; i < history; i++)
          FaChatMessage(role: i.isEven ? 'user' : 'assistant', content: 'm$i'),
      ];

  @override
  List<FaChatMessage> get messages => rows;
  @override
  bool get isStreaming => streaming;
  @override
  String? get error => errorText;

  FaChatMessage _append(String role) {
    final row = FaChatMessage(role: role, content: '');
    rows.add(row);
    return row;
  }

  void thinking(int chunk) {
    final target = currentThinking ??= _append('thinking');
    target.content = 'thinking $chunk';
    notifyListeners();
  }

  void assistantDelta(String delta) {
    final target = currentAssistant ??= _append('assistant');
    target.content += delta;
    notifyListeners();
  }

  void finalizeAssistant(String text) {
    currentAssistant?.content = text;
    currentThinking?.content = 'done';
    currentAssistant = null;
    currentThinking = null;
    notifyListeners();
  }

  void toolCall(String name, String result) {
    rows.add(FaChatMessage(role: 'system', content: '[$name] running'));
    notifyListeners();
    rows.add(FaChatMessage(role: 'tool', content: result, toolName: name));
    notifyListeners();
  }

  void steer(String text) {
    rows.add(FaChatMessage(role: 'user', content: text));
    notifyListeners();
  }

  void endRun() {
    streaming = false;
    currentAssistant = null;
    currentThinking = null;
    notifyListeners();
  }
}

/// Tall viewport: the whole transcript must fit the tree (the ticket's
/// "assert all 30 stay in the widget tree" contract). [capacity] is the
/// FINAL row count (history + the run rows appended on top of it) so
/// every row stays built throughout the run.
Future<void> _pump(
  WidgetTester tester,
  _StreamingHistoryService service, {
  int capacity = 30,
}) async {
  tester.view.physicalSize = Size(800, capacity * 120.0 + 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(home: FaChatScreen(service: service)));
  // flutter_chat_ui's empty chat list schedules a 50ms timer; the reveal
  // gate settles one frame after the first layout.
  await tester.pump(const Duration(seconds: 1));
  await tester.pump(const Duration(milliseconds: 100));
}

/// Plays one stream step and settles the sync (the 50ms debounce timer
/// fires, then the diff applies).
Future<void> _step(WidgetTester tester, void Function() chunk) async {
  chunk();
  await tester.pump(const Duration(milliseconds: 60));
  await tester.pump(const Duration(milliseconds: 60));
}

/// A full run with [calls] tool calls (thinking + streaming reply per
/// call), ended cleanly.
Future<void> _runToolStorm(
  WidgetTester tester,
  _StreamingHistoryService service,
  int calls,
) async {
  await _step(tester, () {
    service
      ..streaming = true
      ..thinking(1);
  });
  for (var t = 0; t < calls; t++) {
    await _step(tester, () => service.toolCall('bash $t', 'ok $t'));
    await _step(tester, () {
      service
        ..streaming = true
        ..assistantDelta('turn $t ')
        ..finalizeAssistant('turn $t done');
    });
  }
  await _step(tester, () => service.endRun());
  await tester.pump(const Duration(milliseconds: 100));
}

int _tileCount(WidgetTester tester) =>
    tester.widgetList(find.byType(ChatMessageTile)).length;

/// Every pre-stream history row (`m0`..`m<n>-1`) is present exactly once.
void _expectHistory(WidgetTester tester, int n, String when) {
  for (var i = 0; i < n; i++) {
    expect(
      find.text('m$i'),
      findsOneWidget,
      reason:
          'history row m$i '
          'disappeared $when',
    );
  }
}
