// gh-2632 — the `token usage:` exit line at the CLI level: the headless
// run prints the leg's economics on the diagnostics channel (AC1 sums,
// AC2 abort partials, AC3 no-usage unknowns, AC4 compaction counter, AC5
// stable single line).

import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

Usage usage({int input = 0, int output = 0, int cacheRead = 0}) => Usage(
  input: input,
  output: output,
  cacheRead: cacheRead,
  cacheWrite: 0,
  totalTokens: input + output + cacheRead,
  cost: const UsageCost(),
);

/// A stream function whose LAST turn hangs until the run's cancel token
/// fires (the interrupt), then reports aborted — the AC2 abort surface.
AssistantMessageEventStream abortableLastTurn(
  Model model,
  Context context, {
  CancelToken? cancelToken,
  required List<List<AssistantMessageEvent>> turns,
}) {
  final stream = AssistantMessageEventStream();
  if (turns.isNotEmpty) {
    for (final event in turns.removeAt(0)) {
      stream.push(event);
    }
    stream.end();
    return stream;
  }
  unawaited(() async {
    while (!(cancelToken?.isCancelled ?? false)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final empty = testAssistant();
    final partial = testAssistant(
      content: const [TextContent(text: '')],
      stopReason: StopReason.aborted,
    );
    stream
      ..push(StartEvent(partial: empty))
      ..push(DoneEvent(reason: StopReason.aborted, message: partial))
      ..end();
  }());
  return stream;
}

/// A toolUse turn whose assistant message carries [usage] — a real
/// multi-turn run needs the first turn to end on a tool call.
List<AssistantMessageEvent> toolTurnWithUsage(
  List<ToolCall> calls, {
  Usage? usage,
}) {
  final empty = testAssistant();
  final partial = testAssistant(
    content: calls,
    stopReason: StopReason.toolUse,
    usage: usage,
  );
  final events = <AssistantMessageEvent>[StartEvent(partial: empty)];
  for (var i = 0; i < calls.length; i++) {
    events
      ..add(ToolCallStartEvent(contentIndex: i, partial: empty))
      ..add(
        ToolCallEndEvent(contentIndex: i, toolCall: calls[i], partial: partial),
      );
  }
  events.add(DoneEvent(reason: StopReason.toolUse, message: partial));
  return events;
}

AgentCli headlessCli(
  MemoryExecutionEnv env,
  FakeCliIO io,
  StreamFunction stream,
) => AgentCli(
  config: AgentCliConfig(
    systemPrompt: tinyPrompt,
    runtimeTools: tinyTools(const ['read', 'bash']),
    model: testModel,
    apiKey: 'k',
    env: env,
    sessionRoot: '/sessions',
    homeDir: '/home',
    providerKind: 'openai-completions',
  ),
  io: io,
  streamFunction: stream,
  version: '0.0.0-test',
);

void main() {
  late MemoryExecutionEnv env;
  late FakeCliIO io;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    io = FakeCliIO();
  });

  tearDown(() => io.close());

  String? usageLine(String output) => output
      .split('\n')
      .where((line) => line.startsWith('token usage: '))
      .singleOrNull;

  group('headless exit line', () {
    test('AC1/AC5: prints once, stable prefix, numbers equal the run\'s '
        'provider-reported usage', () async {
      env.writeFile('a.txt', 'content');
      final cli = headlessCli(
        env,
        io,
        FakeStreamFunction([
          toolTurnWithUsage(const [
            ToolCall(id: 't1', name: 'read', arguments: {'path': 'a.txt'}),
          ], usage: usage(input: 100, output: 50)),
          textTurn('two', usage: usage(input: 30, output: 20, cacheRead: 900)),
        ]).call,
      );

      expect(await cli.runHeadless('count things'), 0);

      final line = usageLine(io.out.toString());
      expect(line, isNotNull, reason: io.out.toString());
      // Stable prefix + fixed field order + a real duration clause
      // (the AC5 grep fixture; the duration shape is formatPassDuration's
      // — asserted in the pure unit tests).
      expect(
        line,
        matches(
          RegExp(
            r'^token usage: requests=2 input=130 inputCached=900 '
            r'output=70 compactions=0 duration=\S+$',
          ),
        ),
      );
    });

    test(
      'AC3: a provider without usage reporting prints unknown fields',
      () async {
        env.writeFile('b.txt', 'content');
        final cli = headlessCli(
          env,
          io,
          FakeStreamFunction([
            toolTurnWithUsage(const [
              ToolCall(id: 't1', name: 'read', arguments: {'path': 'b.txt'}),
            ]),
            textTurn('still silent'),
          ]).call,
        );

        expect(await cli.runHeadless('say something'), 0);

        final line = usageLine(io.out.toString());
        expect(line, isNotNull);
        expect(line, contains('requests=2'));
        expect(line, contains('input=unknown'));
        expect(line, contains('inputCached=unknown'));
        expect(line, contains('output=unknown'));
        expect(line, contains('compactions=0'));
      },
    );

    test(
      'AC2: an abort mid-run still prints the line with partial totals',
      () async {
        final turns = [
          textTurn('done first', usage: usage(input: 40, output: 10)),
        ];
        final cli = headlessCli(
          env,
          io,
          (model, context, {cancelToken}) => abortableLastTurn(
            model,
            context,
            cancelToken: cancelToken,
            turns: turns,
          ),
        );

        final run = cli.runHeadless('go');
        // Abort mid-stream once the first turn settled and the second hangs.
        for (var i = 0; i < 4000; i++) {
          if (cli.isBusy) break;
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
        io.interrupt();
        final exitCode = await run.timeout(const Duration(seconds: 30));

        expect(exitCode, anyOf(0, 1, 130));
        final line = usageLine(io.out.toString());
        expect(line, isNotNull, reason: 'the abort path must still print');
        expect(line, contains('input=40'));
        expect(line, contains('output=10'));
      },
    );
  });

  group('compactions counter (AC4)', () {
    // The gh-2507 exit-compaction fixture: a ~12k-token read clears the
    // 4096-token exit floor while staying under the mid-run trigger, so
    // the run's ONE compaction event is the exit pass — its
    // `compacted at exit` marker must be exactly what compactions=1
    // counts.
    late MemoryExecutionEnv env;
    late FakeCliIO io;

    setUp(() {
      env = MemoryExecutionEnv(cwd: '/work');
      io = FakeCliIO();
      env.writeFile('big.txt', List.filled(1080, 'x' * 45).join('\n'));
    });

    tearDown(() => io.close());

    AgentCli compactionCli(FakeStreamFunction stream) => AgentCli(
      config: AgentCliConfig(
        systemPrompt: tinyPrompt,
        runtimeTools: tinyTools(const ['read', 'bash']),
        model: const Model(
          id: 'test-model',
          api: 'test-api',
          provider: 'test-provider',
          baseUrl: 'https://example.test',
          contextWindow: 131072,
          maxTokens: 4096,
        ),
        apiKey: 'k',
        env: env,
        sessionRoot: '/sessions',
        homeDir: '/home',
        providerKind: 'openai-completions',
        compactionEngine: CompactionEngine.classic,
        compactionSettings: const CompactionSettings(
          enabled: true,
          reserveTokens: 100,
          keepRecentTokens: 100,
        ),
        initialOverheadCalibration: const OverheadCalibration(
          1.0,
          measured: true,
        ),
      ),
      io: io,
      streamFunction: stream.call,
      version: '0.0.0-test',
    );

    test('compactions counts the compacted-at-exit marker event', () async {
      final cli = compactionCli(
        FakeStreamFunction([
          toolTurn(const [
            ToolCall(id: 't1', name: 'read', arguments: {'path': 'big.txt'}),
          ]),
          textTurn('task complete: all files counted'),
          textTurn('checkpoint: original ask "count the words"; tests green'),
        ]),
      );

      expect(await cli.runHeadless('count the words'), 0);

      final output = io.out.toString();
      // The marker event really printed (the counter's source).
      expect(output, contains('compacted at exit'));
      final line = usageLine(output);
      expect(line, isNotNull, reason: output);
      expect(line, contains('compactions=1'));
    });
  });

  group('REPL exit line', () {
    test(
      'a line-mode REPL /exit prints the leg line with the turn usage',
      () async {
        final cli = headlessCli(
          env,
          io,
          FakeStreamFunction([
            textTurn('ok', usage: usage(input: 100, output: 50)),
          ]).call,
        );
        final run = cli.run();
        await io.out.waitUntilContains('fa> ');
        io.sendLine('hi');
        await io.out.waitUntilContains('ok');
        io.sendLine('/exit');
        await run;

        final line = usageLine(io.out.toString());
        expect(line, isNotNull, reason: io.out.toString());
        expect(line, contains('requests=1'));
        expect(line, contains('input=100'));
        expect(line, contains('output=50'));
      },
    );
  });

  group('task-child spend folds into the leg meter (gh-2632 rework)', () {
    test(
      'a spawned task child usage lands in runUsage and the exit line',
      () async {
        const childTask = 'child-task: count the files';
        // Routes by task-fragment containment: the CHILD's context embeds
        // the task text (its turns carry the usage), the parent's does not.
        AssistantMessageEventStream route(
          Model model,
          Context context, {
          CancelToken? cancelToken,
        }) {
          var isChild = false;
          for (final message in context.messages.reversed) {
            if (message is UserMessage) {
              final content = message.content;
              final text = content is String
                  ? content
                  : [
                      for (final block
                          in content is List<ContentBlock> ? content : const [])
                        if (block is TextContent) block.text,
                    ].join('\n');
              isChild = text.contains(childTask);
              break;
            }
          }
          return FakeStreamFunction([
            textTurn(
              'child counted the files',
              usage: usage(input: 300, output: 40),
            ),
          ]).call(model, context, cancelToken: cancelToken);
        }

        final cli = headlessCli(env, io, route);
        final run = cli.run();
        await io.out.waitUntilContains('fa> ');

        final result = await cli.taskConfig.executor.runSpawn(
          item: const TaskItem(name: 'Scout', task: childTask),
          index: 0,
          context: 'ctx',
        );
        expect(result.status, TaskSpawnStatus.completed);

        // The meter sees the child turn: requests=1, the full split.
        final line = cli.runUsage.line();
        expect(line, contains('requests=1'));
        expect(line, contains('input=300'));
        expect(line, contains('inputCached=0'));
        expect(line, contains('output=40'));

        io.sendLine('/exit');
        await run;
        // And the printed exit line carries the child's spend too.
        final printed = usageLine(io.out.toString());
        expect(printed, isNotNull, reason: io.out.toString());
        expect(printed, contains('input=300'));
        expect(printed, contains('output=40'));
      },
    );
  });
}
