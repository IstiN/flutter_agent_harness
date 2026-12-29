import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// gh-2495 — the anti-poll guard in the agent loop: a scripted provider
/// emitting the poll pattern with VARYING job ids (the shape gh-2461's
/// identical-call guard provably cannot catch — factory run 46186528757,
/// 201 × `sleep 55; echo tick` + 214 × `bash_job output/status`, ids
/// sh-1…sh-213) gets the steering notice after 3 unchanged cycles and an
/// honest abort at 6; a legitimate watch loop with CHANGING log output is
/// never flagged; the detector composes with the gh-2461 guard as a
/// distinct rule (no double notice on the same turn); steering resets the
/// poll streak.
void main() {
  const model = Model(
    id: 'test-model',
    api: 'test-api',
    provider: 'test-provider',
    baseUrl: 'https://example.test',
    contextWindow: 100000,
    maxTokens: 4096,
  );

  AssistantMessage assistant({
    List<ContentBlock> content = const [],
    StopReason stopReason = StopReason.stop,
  }) => AssistantMessage(
    content: content,
    api: model.api,
    provider: model.provider,
    model: model.id,
    usage: Usage.zero,
    stopReason: stopReason,
    timestamp: DateTime.utc(2026),
  );

  ToolCall bashTick(String id, {String command = 'sleep 55; echo tick'}) =>
      ToolCall(id: id, name: 'bash', arguments: {'command': command});

  ToolCall jobRead(String id, int job) => ToolCall(
    id: id,
    name: 'bash_job',
    arguments: {'action': 'output', 'id': 'sh-$job'},
  );

  List<AssistantMessageEvent> toolTurn(List<ToolCall> calls) {
    final partial = assistant(content: calls, stopReason: StopReason.toolUse);
    final events = <AssistantMessageEvent>[StartEvent(partial: assistant())];
    for (var i = 0; i < calls.length; i++) {
      events
        ..add(ToolCallStartEvent(contentIndex: i, partial: assistant()))
        ..add(
          ToolCallEndEvent(
            contentIndex: i,
            toolCall: calls[i],
            partial: partial,
          ),
        );
    }
    events.add(DoneEvent(reason: StopReason.toolUse, message: partial));
    return events;
  }

  List<AssistantMessageEvent> textTurn(String text) {
    final partial = assistant(content: [TextContent(text: text)]);
    return [
      StartEvent(partial: assistant()),
      TextStartEvent(contentIndex: 0, partial: assistant()),
      TextDeltaEvent(contentIndex: 0, delta: text, partial: partial),
      DoneEvent(reason: StopReason.stop, message: partial),
    ];
  }

  /// One poll cycle: foreground no-op tick + `bash_job output` of a FRESH
  /// job id — every call distinct across cycles.
  List<ToolCall> pollCycleCalls(int cycle) => [
    bashTick('tick-$cycle'),
    jobRead('job-$cycle', cycle),
  ];

  /// A run artifact snapshot: every tool call executed, the role list of
  /// each outbound request, every user text per request, and the run
  /// transcript.
  Future<
    ({
      List<ToolCall> executed,
      List<List<String>> requestRoles,
      List<List<String>> userTextsAtRequest,
      List<Message> transcript,
    })
  >
  drive(
    List<List<AssistantMessageEvent>> turns, {
    AgentLoopConfig config = const AgentLoopConfig(model: model),
    List<Tool> tools = const [
      Tool(name: 'bash', description: 'bash', parameters: {}),
      Tool(name: 'bash_job', description: 'bash_job', parameters: {}),
    ],
    ToolExecutionResult Function(ToolCall call)? executor,
  }) async {
    final requestRoles = <List<String>>[];
    final userTextsAtRequest = <List<String>>[];
    var served = 0;
    AssistantMessageEventStream fakeCall(
      Model _,
      Context context, {
      CancelToken? cancelToken,
    }) {
      // Snapshot: the loop MUTATES the handed-out context.
      requestRoles.add([for (final m in context.messages) m.role]);
      userTextsAtRequest.add([
        for (final m in context.messages)
          if (m is UserMessage) userMessageText(m.content),
      ]);
      final out = AssistantMessageEventStream();
      final turn = turns[served.clamp(0, turns.length - 1)];
      served++;
      unawaited(
        Future(() async {
          for (final event in turn) {
            out.push(event);
          }
          out.end();
        }),
      );
      return out;
    }

    final executed = <ToolCall>[];
    final stream = agentLoop(
      prompts: [UserMessage.text('wait for the build')],
      context: Context(messages: [], tools: List.of(tools)),
      config: config,
      streamFunction: fakeCall,
      toolExecutor: (toolCall, cancelToken, _) async {
        executed.add(toolCall);
        if (executor != null) return executor(toolCall);
        return switch (toolCall.name) {
          'bash' => ToolExecutionResult.text('tick\n'),
          'bash_job' => ToolExecutionResult.text(
            '(no output yet) '
            '${toolCall.arguments['id'] ?? '-'}.log',
          ),
          _ => ToolExecutionResult.text('result'),
        };
      },
    );
    await stream.toList();
    return (
      executed: executed,
      requestRoles: requestRoles,
      userTextsAtRequest: userTextsAtRequest,
      transcript: await stream.result,
    );
  }

  int noticeCount(List<String> texts) =>
      texts.where((t) => t.contains('<system-notice>')).length;

  test('poll pattern with VARYING job ids: notice after 3 unchanged '
      'cycles, honest abort at 6 — and gh-2461 never fires', () async {
    // 6 poll cycles + an unreachable settle turn.
    final run = await drive([
      for (var cycle = 1; cycle <= 6; cycle++) toolTurn(pollCycleCalls(cycle)),
      textTurn('build finished'),
    ]);

    // Every call executed (verdict lands after the phase); the 7th
    // provider call never happens — the abort ends the run first.
    expect(run.executed, hasLength(12));
    expect(run.requestRoles, hasLength(6));

    // Cycles 1-2: no notice yet.
    expect(noticeCount(run.userTextsAtRequest[1]), 0);
    expect(noticeCount(run.userTextsAtRequest[2]), 0);

    // The notice armed at cycle 3 rides request 4 as the tail message.
    final notice = run.userTextsAtRequest[3];
    expect(noticeCount(notice), 1, reason: 'exactly ONE notice per turn');
    expect(notice.last, contains('anti-poll guard'));
    expect(notice.last, contains('polling loop'));
    expect(notice.last, contains('headless drain'));

    // THE TICKET'S REASON: the identical-call guard never fires on this
    // run — every call had different arguments (fresh job ids).
    for (final texts in run.userTextsAtRequest) {
      for (final text in texts) {
        expect(
          text,
          isNot(contains('byte-identical')),
          reason: 'gh-2461 must not fire on varying ids',
        );
      }
    }

    // The run ended on an honest error terminal naming the guard.
    final last = run.transcript.last as AssistantMessage;
    expect(last.stopReason, StopReason.error);
    expect(last.errorMessage, contains('anti-poll guard'));
    expect(last.errorMessage, contains('6 consecutive poll cycles'));

    // The transcript keeps the truth: 6 cycles × 2 result pairs +
    // the notice + the stop terminal.
    expect(run.transcript.map((m) => m.role).toList(), [
      'user', // prompt
      'assistant', 'toolResult', 'toolResult', // cycle 1 (tick + job read)
      'assistant', 'toolResult', 'toolResult', // cycle 2
      'assistant', 'toolResult', 'toolResult', // cycle 3
      'user', // the anti-poll notice
      'assistant', 'toolResult', 'toolResult', // cycle 4
      'assistant', 'toolResult', 'toolResult', // cycle 5
      'assistant', 'toolResult', 'toolResult', // cycle 6
      'assistant', // the stop terminal
    ]);
  });

  test('a legitimate watch loop with CHANGING log output is never '
      'flagged', () async {
    var log = 'build started\n';
    final run = await drive(
      [
        for (var cycle = 1; cycle <= 6; cycle++)
          toolTurn(pollCycleCalls(cycle)),
        textTurn('build finished'),
      ],
      executor: (call) {
        if (call.name == 'bash') return ToolExecutionResult.text('tick\n');
        log = '$log\nstep ${log.split('\n').length} done';
        return ToolExecutionResult.text(log);
      },
    );

    expect(run.executed, hasLength(12));
    final last = run.transcript.last as AssistantMessage;
    expect(
      last.stopReason,
      StopReason.stop,
      reason: 'the watch made progress every cycle — no guard fires',
    );
    for (final texts in run.userTextsAtRequest) {
      expect(noticeCount(texts), 0);
    }
  });

  test('composes with gh-2461: distinct rules, ONE notice per turn — '
      'no double-fire on the same call', () async {
    // Byte-identical poll calls (SAME job id every cycle) arm BOTH
    // guards at cycle 3 (identicalCallNoticeThreshold lowered to 3 to
    // force the same-turn tie). Delivery must stay single: the gh-2461
    // verdict wins the tie; the poll guard folds the COMPLEMENT turns,
    // so its notice lands one cycle later and its abort at cycle 7
    // (its streak skipped the shadowed cycle 3).
    final run = await drive(
      [
        for (var cycle = 1; cycle <= 7; cycle++)
          toolTurn([
            bashTick('tick-$cycle'),
            jobRead('job-$cycle', 1), // SAME id — byte-identical turns
          ]),
        textTurn('build finished'),
      ],
      config: const AgentLoopConfig(
        model: model,
        identicalCallNoticeThreshold: 3,
      ),
    );

    // Cycle 3 armed both guards: exactly one notice rides request 4 —
    // the identical-call one (the tie winner).
    expect(noticeCount(run.userTextsAtRequest[3]), 1);
    expect(run.userTextsAtRequest[3].last, contains('loop guard'));
    expect(run.userTextsAtRequest[3].last, contains('byte-identical'));

    // Cycle 4: the poll guard's notice (its streak was armed but the
    // turn was shadowed, so it folded at cycle 4) rides — notices
    // ACCUMULATE in context, so request 5 carries both.
    expect(noticeCount(run.userTextsAtRequest[4]), 2);
    expect(run.userTextsAtRequest[4].last, contains('anti-poll guard'));

    // No double-fire on the same call: at most ONE NEW notice per turn
    // across the whole run.
    for (var i = 1; i < run.userTextsAtRequest.length; i++) {
      final delta =
          noticeCount(run.userTextsAtRequest[i]) -
          noticeCount(run.userTextsAtRequest[i - 1]);
      expect(delta, lessThan(2), reason: 'request $i gained $delta notices');
    }

    // The poll abort (threshold 6) lands at cycle 7 — before the
    // identical abort (threshold 8 would need two more cycles).
    final last = run.transcript.last as AssistantMessage;
    expect(last.stopReason, StopReason.error);
    expect(last.errorMessage, contains('anti-poll guard'));
    expect(last.errorMessage, contains('6 consecutive poll cycles'));
    // All 7 cycles executed (verdict lands after the phase); the settle
    // turn's request never happens.
    expect(run.executed, hasLength(14));
    expect(run.requestRoles, hasLength(7));
  });

  test('a steering message resets the poll streak — the loop is no '
      'longer unattended', () async {
    // One steering message queued: boundary polls fire at the END of
    // each turn, so the THIRD poll (after cycle 2) delivers it. The
    // streak restarts from zero; the notice therefore arms at cycle 5
    // (3 fresh unchanged cycles: 3, 4, 5) and rides request 6 — not
    // request 4.
    var steeringPolls = 0;
    final run = await drive(
      [
        for (var cycle = 1; cycle <= 5; cycle++)
          toolTurn(pollCycleCalls(cycle)),
        textTurn('build finished'),
      ],
      config: AgentLoopConfig(
        model: model,
        getSteeringMessages: () async {
          final third = steeringPolls++ == 2;
          return third
              ? [UserMessage.text('please also check the lint job')]
              : const <Message>[];
        },
      ),
    );

    // No notice through cycle 4 (streak was reset after cycle 2).
    expect(noticeCount(run.userTextsAtRequest[3]), 0);
    expect(
      noticeCount(run.userTextsAtRequest[4]),
      0,
      reason: 'only two unchanged cycles since the steering reset',
    );
    // Cycle 5 completes three fresh unchanged cycles: notice rides
    // request 6.
    expect(noticeCount(run.userTextsAtRequest[5]), 1);
    expect(run.userTextsAtRequest[5].last, contains('anti-poll guard'));

    // The run never aborted — the scripted settle turn ran.
    final last = run.transcript.last as AssistantMessage;
    expect(last.stopReason, StopReason.stop);
    expect(run.executed, hasLength(10));
  });

  test('the guard is fully disabled with noticeThreshold 0', () async {
    final run = await drive([
      for (var cycle = 1; cycle <= 6; cycle++) toolTurn(pollCycleCalls(cycle)),
      textTurn('build finished'),
    ], config: const AgentLoopConfig(model: model, antiPollNoticeThreshold: 0));

    expect(run.executed, hasLength(12));
    final last = run.transcript.last as AssistantMessage;
    expect(last.stopReason, StopReason.stop);
    for (final texts in run.userTextsAtRequest) {
      expect(noticeCount(texts), 0);
    }
  });

  test('abortThreshold 0 keeps the run alive past the notice', () async {
    final run = await drive([
      for (var cycle = 1; cycle <= 8; cycle++) toolTurn(pollCycleCalls(cycle)),
      textTurn('build finished'),
    ], config: const AgentLoopConfig(model: model, antiPollAbortThreshold: 0));

    // The notice still fired (request 4) but no abort: all 8 cycles ran
    // and the settle turn answered.
    expect(noticeCount(run.userTextsAtRequest[3]), 1);
    expect(run.executed, hasLength(16));
    final last = run.transcript.last as AssistantMessage;
    expect(last.stopReason, StopReason.stop);
  });
}
