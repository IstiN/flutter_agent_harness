// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2554 AC4/AC5 — the compaction status IT:
///
/// - **IT-1 (AC4)**: while a compaction run is in flight the service is
///   `isCompacting` (the status surface shows the explicit
///   `Compacting history…` label through the fa_ui run-status row); the
///   flag drops the frame the run completes — completion AND failure
///   (the failure notice is the error surface).
/// - **IT-2 (AC5)**: a message sent WHILE compacting queues behind the
///   engine's own gate and lands exactly once — never lost, never
///   duplicated, and the transcript rebuild keeps it.
library;

import 'dart:async';

import 'package:fa/services/agent_service.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'hand_over_fixture.dart';

Agent _agent(StreamFunction stream, {int contextWindow = 512}) {
  return Agent(
    model: Model(
      id: 'main-model',
      name: 'main-model',
      api: 'anthropic-messages',
      provider: 'anthropic',
      baseUrl: 'https://main.invalid',
      contextWindow: contextWindow,
      maxTokens: 4096,
      input: const ['text'],
    ),
    systemPrompt: '',
    streamFunction: stream,
    toolRegistry: ToolRegistry(const []),
  );
}

/// Ordinary turns answer at once; a summarization-shaped call (structured
/// judge/checkpoint, classic summary, merged hand-over) stalls until
/// [gate] completes, then answers [text]. Answers the merged hand-over
/// with a valid transfer so the merged mode succeeds.
StreamFunction _stalledSummarizer(Completer<void> gate, String text) {
  bool isSummarization(Context context) =>
      context.systemPrompt == summarizationSystemPrompt ||
      context.systemPrompt == hideJudgeSystemPrompt ||
      context.systemPrompt == structuredCheckpointPrompt ||
      isHandOverCall(context);
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    if (!isSummarization(context)) {
      stream.push(
        DoneEvent(
          reason: StopReason.stop,
          message: AssistantMessage(
            content: [TextContent(text: text)],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage.zero,
            stopReason: StopReason.stop,
            timestamp: DateTime.now(),
          ),
        ),
      );
      stream.end();
      return stream;
    }
    unawaited(
      gate.future
          .then((_) {
            final reply = isHandOverCall(context)
                ? handOverReplyFor(context, text: text)
                : text;
            stream.push(
              DoneEvent(
                reason: StopReason.stop,
                message: AssistantMessage(
                  content: [TextContent(text: reply)],
                  api: model.api,
                  provider: model.provider,
                  model: model.id,
                  usage: Usage.zero,
                  stopReason: StopReason.stop,
                  timestamp: DateTime.now(),
                ),
              ),
            );
            stream.end();
          })
          .catchError((Object _) {
            stream.end();
          }),
    );
    return stream;
  };
}

/// Errors every summarization-shaped call; answers ordinary turns with
/// [text] (the IT-2 failure-leg fixture of the compaction IT harness).
StreamFunction _failingSummarizer(String text) {
  bool isSummarization(Context context) =>
      context.systemPrompt == summarizationSystemPrompt ||
      context.systemPrompt == hideJudgeSystemPrompt ||
      context.systemPrompt == structuredCheckpointPrompt;
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    if (isSummarization(context)) {
      stream.push(
        DoneEvent(
          reason: StopReason.error,
          message: AssistantMessage(
            content: const [],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage.zero,
            stopReason: StopReason.error,
            errorMessage: 'summary backend down',
            timestamp: DateTime.now(),
          ),
        ),
      );
    } else {
      stream.push(
        DoneEvent(
          reason: StopReason.stop,
          message: AssistantMessage(
            content: [TextContent(text: text)],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage.zero,
            stopReason: StopReason.stop,
            timestamp: DateTime.now(),
          ),
        ),
      );
    }
    stream.end();
    return stream;
  };
}

void main() {
  test('IT-1 AC4: isCompacting rises with the engine run and falls on '
      'completion', () async {
    final gate = Completer<void>();
    final service = AgentService(
      agent: _agent(_stalledSummarizer(gate, 'the compacted summary')),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
    addTearDown(service.dispose);
    await service.initialize();

    expect(service.isCompacting, isFalse);
    for (final c in ['x', 'y']) {
      await service.sendText(c * 600);
      await service.waitForIdle();
    }
    // The third turn's post-run compaction stalls on the gate — the idle
    // boundary WAITS for the finalizer (issue #1102), so the last turn
    // runs unawaited and the test pumps until the engine holds the gate.
    final turn = service.sendText('z' * 600);
    final idle = service.waitForIdle();
    final sw = Stopwatch()..start();
    while (!service.isCompacting && sw.elapsed < const Duration(seconds: 10)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(
      service.isCompacting,
      isTrue,
      reason: 'AC4: the status label rides the gate while the engine runs',
    );

    gate.complete();
    await turn;
    await idle;
    expect(
      service.isCompacting,
      isFalse,
      reason: 'AC4: the label drops the frame the run completes',
    );
    // The compacted transcript rendered: the summary is a compaction CARD
    // (never a user bubble), and the wire text stays in its content.
    expect(
      service.messages
          .where((m) => m.role == 'user')
          .where((m) => m.content.contains('compacted into the following'))
          .length,
      0,
      reason: 'AC1: the classic summary never renders as a user bubble',
    );
    expect(
      service.messages.any(
        (m) => m.role == 'compaction' && m.data is FaChatCompactionCard,
      ),
      isTrue,
    );
    expect(service.error, isNull);
  });

  test('IT-1 AC4: isCompacting falls on FAILURE (the notice is the error '
      'surface)', () async {
    final service = AgentService(
      agent: _agent(_failingSummarizer('r' * 1200), contextWindow: 512),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
    );
    addTearDown(service.dispose);
    await service.initialize();

    for (final c in ['a', 'b']) {
      await service.sendText(c * 200);
      await service.waitForIdle();
    }
    await service.waitForIdle();
    expect(service.isCompacting, isFalse);
    expect(service.error, isNull);
    expect(
      service.messages.any(
        (m) => m.role == 'system' && m.content.contains('Context compaction'),
      ),
      isTrue,
      reason: 'the failure notice is the error surface (gh-1077 AC2)',
    );
  });

  test(
    'IT-2 AC5: a message sent while compacting lands exactly once',
    () async {
      final gate = Completer<void>();
      final service = AgentService(
        agent: _agent(_stalledSummarizer(gate, 'the compacted summary')),
        env: MemoryExecutionEnv(),
        sessionsRoot: '/sessions',
      );
      addTearDown(service.dispose);
      await service.initialize();

      for (final c in ['x', 'y']) {
        await service.sendText(c * 600);
        await service.waitForIdle();
      }
      final turn = service.sendText('z' * 600);
      final idle = service.waitForIdle();
      final sw = Stopwatch()..start();
      while (!service.isCompacting &&
          sw.elapsed < const Duration(seconds: 10)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(service.isCompacting, isTrue);

      // The user sends WHILE the engine holds the gate: the prompt path
      // queues behind it (GOAL #2394 D9) — never racing, never lost.
      final during = service.sendText('during compaction');
      gate.complete();
      await turn;
      await during;
      await idle;
      // Run 4 (the queued send) races the run-3 idle boundary — settle it.
      await service.waitForIdle();

      final lands = service.messages
          .where((m) => m.role == 'user' && m.content == 'during compaction')
          .length;
      expect(
        lands,
        1,
        reason: 'AC5: exactly once — never lost, never duplicated',
      );
      expect(
        service.agentForTest.state.messages
            .where(
              (m) =>
                  m is UserMessage &&
                  m.content is String &&
                  m.content as String == 'during compaction',
            )
            .length,
        1,
        reason: 'AC5: the live context carries it exactly once too',
      );
    },
  );
}
