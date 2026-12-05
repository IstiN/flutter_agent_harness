@TestOn('vm')
library;

/// gh-2632 rework: the leg's `token usage:` exit line must cover the
/// WHOLE run — task children's assistant turns are assistant turns of
/// the run. The executor already observes every child turn where it
/// bills the subagent registry (`_billChildUsage`); this pin adds the
/// `onChildTurnUsage` sink so the host folds the same per-turn
/// `AssistantMessage.usage` (with the uncached/cache-read/output split
/// the registry alone folds away) into the leg meter.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/usage/run_usage_line.dart';
import 'package:test/test.dart';

import '../support/scripted_stream_harness.dart';

AssistantMessageEventStream _immediate(List<AssistantMessageEvent> events) {
  final stream = AssistantMessageEventStream();
  for (final event in events) {
    stream.push(event);
  }
  stream.end();
  return stream;
}

AgentTool _fakeTool(String name) {
  return AgentTool(
    name: name,
    description: '$name tool',
    tier: ApprovalTier.read,
    execute: (arguments, cancelToken, onUpdate) async =>
        ToolExecutionResult.text('$name result'),
  );
}

Usage _usage({int input = 0, int cacheRead = 0, int output = 0}) {
  return Usage(
    input: input,
    cacheRead: cacheRead,
    output: output,
    cacheWrite: 0,
    totalTokens: input + cacheRead + output,
    cost: UsageCost(),
  );
}

TaskExecutor _executor(
  List<AssistantMessageEventStream Function()> turns, {
  void Function(Usage usage)? onChildTurnUsage,
  SubagentManager? subagentManager,
}) {
  final scripted = turns.iterator;
  return TaskExecutor(
    childTools: [_fakeTool('read')],
    streamFunction: () => (model, context, {cancelToken}) {
      scripted.moveNext();
      return scripted.current();
    },
    model: () => testModel,
    registry: TaskAgentRegistry(const []),
    semaphore: Semaphore(2),
    store: AgentOutputStore(),
    subagentManager: subagentManager,
    onChildTurnUsage: onChildTurnUsage,
  );
}

void main() {
  test('a reported child turn reaches the sink with the full split', () async {
    final seen = <Usage>[];
    final executor = _executor([
      () => _immediate(
        textTurn('child done', usage: _usage(input: 100, output: 50)),
      ),
    ], onChildTurnUsage: seen.add);

    final result = await executor.runSpawn(
      item: const TaskItem(name: 'scout', task: 'count the files'),
      index: 0,
      context: 'ctx',
    );

    expect(result.status, TaskSpawnStatus.completed);
    expect(seen, hasLength(1));
    expect(seen.single.input, 100);
    expect(seen.single.output, 50);
    // The registry alone folds cacheRead out — the sink must NOT.
    expect(seen.single.cacheRead, 0);
  });

  test('a multi-turn child reaches the sink once per turn, in order', () async {
    final seen = <Usage>[];
    final executor = _executor([
      () => _immediate(
        toolTurn(const [
          ToolCall(id: 't1', name: 'read', arguments: {'path': 'a.txt'}),
        ]),
      ),
      () => _immediate(
        textTurn('all counted', usage: _usage(input: 200, output: 70)),
      ),
    ], onChildTurnUsage: seen.add);

    final result = await executor.runSpawn(
      item: const TaskItem(name: 'scout', task: 'count the files'),
      index: 0,
      context: 'ctx',
    );

    expect(result.status, TaskSpawnStatus.completed);
    expect(seen, hasLength(2));
    expect(seen.last.input, 200);
    expect(seen.last.output, 70);
  });

  test('an unreported child turn still reaches the sink (requests stay '
      'honest; the meter keeps unknown fields)', () async {
    final seen = <Usage>[];
    final executor = _executor([
      () => _immediate(textTurn('child done')),
    ], onChildTurnUsage: seen.add);

    final result = await executor.runSpawn(
      item: const TaskItem(name: 'scout', task: 'count the files'),
      index: 0,
      context: 'ctx',
    );

    expect(result.status, TaskSpawnStatus.completed);
    expect(seen, hasLength(1));
    // The meter fed from the sink stays honest: requests=1, unknowns.
    final meter = RunUsageMeter();
    for (final usage in seen) {
      meter.addTurn(usage);
    }
    expect(meter.line(), contains('requests=1'));
    expect(meter.line(), contains('input=unknown'));
    expect(meter.line(), contains('output=unknown'));
  });

  test('the sink rides the registry billing path — a null manager does '
      'not disable it', () async {
    final seen = <Usage>[];
    final executor = _executor(
      [
        () => _immediate(
          textTurn('child done', usage: _usage(input: 30, output: 5)),
        ),
      ],
      onChildTurnUsage: seen.add,
      subagentManager: null,
    );

    final result = await executor.runSpawn(
      item: const TaskItem(name: 'scout', task: 'count the files'),
      index: 0,
      context: 'ctx',
    );

    expect(result.status, TaskSpawnStatus.completed);
    expect(seen, hasLength(1));
    expect(seen.single.input, 30);
  });
}
