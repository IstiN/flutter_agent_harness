import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

const _model = Model(
  id: 'parent-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: 100000,
  maxTokens: 4096,
);

AssistantMessage _assistant({
  List<ContentBlock> content = const [],
  StopReason stopReason = StopReason.stop,
  String? errorMessage,
}) {
  return AssistantMessage(
    content: content,
    api: 'test-api',
    provider: 'test-provider',
    model: 'test-model',
    usage: Usage.zero,
    stopReason: stopReason,
    errorMessage: errorMessage,
    timestamp: DateTime.utc(2026),
  );
}

/// A scripted turn: stream start, text delta, done.
List<AssistantMessageEvent> _textTurn(String text) {
  final empty = _assistant();
  final partial = _assistant(content: [TextContent(text: text)]);
  return [
    StartEvent(partial: empty),
    TextStartEvent(contentIndex: 0, partial: empty),
    TextDeltaEvent(contentIndex: 0, delta: text, partial: partial),
    DoneEvent(reason: StopReason.stop, message: partial),
  ];
}

/// A scripted turn that ends with a tool call.
List<AssistantMessageEvent> _toolTurn(
  String toolName, [
  Map<String, dynamic>? args,
]) {
  final empty = _assistant();
  final call = ToolCall(
    id: 'call-1',
    name: toolName,
    arguments: args ?? const {},
  );
  final partial = _assistant(content: [call], stopReason: StopReason.toolUse);
  return [
    StartEvent(partial: empty),
    ToolCallStartEvent(contentIndex: 0, partial: empty),
    ToolCallEndEvent(contentIndex: 0, toolCall: call, partial: partial),
    DoneEvent(reason: StopReason.toolUse, message: partial),
  ];
}

/// A scripted provider error turn.
List<AssistantMessageEvent> _errorTurn(String errorMessage) {
  return [
    StartEvent(partial: _assistant()),
    ErrorEvent(
      reason: StopReason.error,
      error: _assistant(
        stopReason: StopReason.error,
        errorMessage: errorMessage,
      ),
    ),
  ];
}

/// One scripted route: calls whose last user message contains [match] replay
/// [turns] in order (one per call).
typedef _Rule = ({String match, List<List<AssistantMessageEvent>> turns});

/// Scripted fake [StreamFunction] for child agents: routes each call to a
/// turn queue by matching the last user message, and records every context
/// and model it was called with. Calls with no matching turns left answer a
/// default 'done' turn.
final class _ScriptedStream {
  _ScriptedStream([List<_Rule> rules = const []]) : _rules = List.of(rules);

  final List<_Rule> _rules;
  final contexts = <Context>[];
  final models = <Model>[];

  int get calls => contexts.length;

  /// The text of the most recent user message in [context] (children prompt
  /// with plain text; tool results in between do not hide the assignment).
  static String lastUserText(Context context) {
    for (final message in context.messages.reversed) {
      if (message is UserMessage) {
        final content = message.content;
        if (content is String) return content;
        if (content is List<ContentBlock>) {
          return content.whereType<TextContent>().map((b) => b.text).join('\n');
        }
      }
    }
    return '';
  }

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    contexts.add(
      Context(
        systemPrompt: context.systemPrompt,
        messages: List.of(context.messages),
        tools: context.tools,
      ),
    );
    models.add(model);
    final text = lastUserText(context);
    for (final rule in _rules) {
      if (text.contains(rule.match) && rule.turns.isNotEmpty) {
        final events = rule.turns.removeAt(0);
        return _streamOf(events);
      }
    }
    return _streamOf(_textTurn('done'));
  }

  static AssistantMessageEventStream _streamOf(
    List<AssistantMessageEvent> events,
  ) {
    final stream = AssistantMessageEventStream();
    for (final event in events) {
      stream.push(event);
    }
    stream.end();
    return stream;
  }
}

AgentTool _fakeTool(String name, ApprovalTier tier) {
  return AgentTool(
    name: name,
    description: '$name tool',
    tier: tier,
    execute: (arguments, cancelToken, onUpdate) async =>
        ToolExecutionResult.text('$name result'),
  );
}

List<AgentTool> _pool() => [
  _fakeTool('read', ApprovalTier.read),
  _fakeTool('write', ApprovalTier.write),
  _fakeTool('bash', ApprovalTier.exec),
];

final class _Harness {
  _Harness(this.tool, this.config, this.stream);

  final AgentTool tool;
  final TaskToolConfig config;
  final _ScriptedStream stream;
}

_Harness _harness({
  List<_Rule> rules = const [],
  List<AgentTool>? childTools,
  int maxConcurrent = defaultTaskMaxConcurrent,
  bool defaultBackground = false,
  List<TaskAgentDefinition> agentTypes = const [],
  ModelRolesResolver? rolesResolver,
  _ScriptedStream? stream,
  Model model = _model,
}) {
  final s = stream ?? _ScriptedStream(rules);
  final config = TaskToolConfig(
    childTools: childTools ?? _pool(),
    streamFunction: () => s.call,
    model: () => model,
    rolesResolver: rolesResolver,
    agentTypes: agentTypes,
    maxConcurrent: maxConcurrent,
    defaultBackground: defaultBackground,
  );
  return _Harness(taskTool(config: config), config, s);
}

String _resultText(ToolExecutionResult result) {
  return result.content.whereType<TextContent>().map((b) => b.text).join('\n');
}

Context _contextFor(_ScriptedStream stream, String fragment) {
  return stream.contexts.firstWhere(
    (context) => _ScriptedStream.lastUserText(context).contains(fragment),
  );
}

List<String> _toolNames(Context context) {
  return [for (final tool in context.tools ?? const <Tool>[]) tool.name];
}

const _findingsSchema = {
  'type': 'object',
  'properties': {
    'summary': {'type': 'string'},
    'findings': {
      'type': 'array',
      'items': {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
        },
        'required': ['path'],
      },
    },
  },
  'required': ['summary', 'findings'],
};

void main() {
  group('batch fan-out', () {
    test('N items complete with typed, ordered results', () async {
      final h = _harness(
        rules: [
          (match: 'first job', turns: [_textTurn('result one')]),
          (
            match: 'second job',
            turns: [_textTurn('{"summary": "two", "findings": []}')],
          ),
          (match: 'third job', turns: [_textTurn('result three')]),
        ],
      );
      final result = await h.tool.execute(
        {
          'context': 'shared ctx',
          'tasks': [
            {'name': 'One', 'task': 'first job'},
            {
              'name': 'Two',
              'agent': 'explore',
              'task': 'second job',
              'outputSchema': _findingsSchema,
            },
            {'name': 'Three', 'agent': 'review', 'task': 'third job'},
          ],
        },
        null,
        null,
      );

      final text = _resultText(result);
      expect(text, contains('3 subagents finished'));
      expect(text, isNot(contains('failed')));
      final one = text.indexOf('## One (task) — ok');
      final two = text.indexOf('## Two (explore) — ok [schema: valid]');
      final three = text.indexOf('## Three (review) — ok');
      expect(one, greaterThanOrEqualTo(0));
      expect(two, greaterThan(one));
      expect(three, greaterThan(two));
      expect(text, contains('result one'));
      expect(text, contains('[Full output: agent://One]'));

      // Typed outputs are addressable: the schema item's stored output IS
      // the validated JSON object.
      final resolution = resolveAgentUrl(
        'agent://Two/summary',
        h.config.outputs,
      );
      expect(resolution.content, '"two"');
      expect(h.config.outputs.get('One'), 'result one');
      // Results are ordered (text sections above); the store is in
      // completion order, which concurrent spawns do not guarantee.
      expect(
        h.config.outputs.availableIds,
        containsAll(<String>['One', 'Two', 'Three']),
      );
    });

    test(
      'children inherit the LIVE parent wiring, not the boot wiring',
      () async {
        // Issue #44: the config froze the parent adapter at construction, so
        // a host that re-authenticates or switches provider mid-session
        // (`/provider`, an SSO token refresh) spawned workers on the stale
        // (401) credential while the parent ran on the live one. The wiring
        // accessors must resolve per spawn.
        final bootStream = _ScriptedStream();
        final liveStream = _ScriptedStream([
          (match: 'delegate it', turns: [_textTurn('delegated')]),
        ]);
        var live = bootStream.call;
        final config = TaskToolConfig(
          childTools: _pool(),
          streamFunction: () => live,
          model: () => _model,
        );
        final tool = taskTool(config: config);
        // The host re-points its wiring AFTER the config was built (the
        // re-auth step) and BEFORE the first spawn.
        live = liveStream.call;
        await tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'task': 'delegate it'},
            ],
          },
          null,
          null,
        );
        expect(liveStream.calls, 1);
        expect(bootStream.calls, 0);
      },
    );

    test('shared context lands in every child system prompt', () async {
      final h = _harness();
      await h.tool.execute(
        {
          'context': 'THE SHARED BACKGROUND',
          'tasks': [
            {'task': 'job a'},
            {'task': 'job b'},
          ],
        },
        null,
        null,
      );
      expect(h.stream.calls, 2);
      for (final context in h.stream.contexts) {
        expect(context.systemPrompt, contains('# CONTEXT'));
        expect(context.systemPrompt, contains('THE SHARED BACKGROUND'));
      }
    });

    test('unnamed items get the capitalized agent type, uniquified', () async {
      final h = _harness();
      await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'agent': 'explore', 'task': 'job a'},
            {'agent': 'explore', 'task': 'job b'},
            {'task': 'job c'},
          ],
        },
        null,
        null,
      );
      expect(
        h.config.outputs.availableIds,
        containsAll(<String>['Explore', 'Explore-2', 'Task']),
      );
    });

    test('a child tool call round-trips through the loop', () async {
      final h = _harness(
        rules: [
          (
            match: 'read then report',
            turns: [_toolTurn('read'), _textTurn('the report')],
          ),
        ],
      );
      final result = await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'task': 'read then report'},
          ],
        },
        null,
        null,
      );
      expect(_resultText(result), contains('the report'));
      // Two model calls: the tool-call turn and the final answer.
      expect(h.stream.calls, 2);
    });

    test(
      'a child failure becomes a per-item error entry, not a batch failure',
      () async {
        final h = _harness(
          rules: [
            (match: 'bad job', turns: [_errorTurn('provider exploded')]),
            (match: 'good job', turns: [_textTurn('fine')]),
          ],
        );
        final result = await h.tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'name': 'Bad', 'task': 'bad job'},
              {'name': 'Good', 'task': 'good job'},
            ],
          },
          null,
          null,
        );
        final text = _resultText(result);
        expect(text, contains('— 1 failed'));
        expect(text, contains('## Bad (task) — failed'));
        expect(text, contains('provider exploded'));
        expect(text, contains('## Good (task) — ok'));
      },
    );

    test('progress streams through onUpdate', () async {
      final h = _harness();
      final updates = <String>[];
      await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'name': 'Solo', 'task': 'job a'},
          ],
        },
        null,
        (partial) => updates.add(_resultText(partial)),
      );
      expect(updates, isNotEmpty);
      expect(updates.last, contains('1/1 settled'));
      expect(updates.last, contains('✓ Solo (task) — done'));
    });
  });

  group('concurrency', () {
    test('the session semaphore bounds concurrent children', () async {
      var inFlight = 0;
      var maxSeen = 0;
      AssistantMessageEventStream gated(
        Model model,
        Context context, {
        CancelToken? cancelToken,
      }) {
        inFlight++;
        if (inFlight > maxSeen) maxSeen = inFlight;
        final stream = AssistantMessageEventStream();
        Timer(const Duration(milliseconds: 60), () {
          inFlight--;
          for (final event in _textTurn('done')) {
            stream.push(event);
          }
          stream.end();
        });
        return stream;
      }

      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => gated,
        model: () => _model,
        maxConcurrent: 2,
      );
      final tool = taskTool(config: config);
      await tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            for (var i = 0; i < 5; i++) {'task': 'job $i'},
          ],
        },
        null,
        null,
      );
      expect(maxSeen, 2);
      expect(config.outputs.availableIds, hasLength(5));
    });
  });

  group('agent-type registry', () {
    test(
      'explore is read-only, the default worker keeps write tools',
      () async {
        final h = _harness();
        await h.tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'agent': 'explore', 'task': 'scout the code'},
              {'task': 'do the work'},
            ],
          },
          null,
          null,
        );
        expect(_toolNames(_contextFor(h.stream, 'scout the code')), ['read']);
        expect(_toolNames(_contextFor(h.stream, 'do the work')), [
          'read',
          'write',
          'bash',
        ]);
      },
    );

    test('review is read-only too', () async {
      final h = _harness();
      await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'agent': 'review', 'task': 'review the diff'},
          ],
        },
        null,
        null,
      );
      expect(_toolNames(_contextFor(h.stream, 'review the diff')), ['read']);
    });

    test(
      'the child surface never contains task (no nested task calls)',
      () async {
        final h = _harness(childTools: _pool());
        // The host's pool includes the task tool itself.
        h.config.childTools.add(h.tool);
        await h.tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'task': 'do the work'},
            ],
          },
          null,
          null,
        );
        final names = _toolNames(_contextFor(h.stream, 'do the work'));
        expect(names, isNot(contains('task')));
        expect(names, containsAll(['read', 'write', 'bash']));
      },
    );

    test('config types override built-ins and add allowlisted types', () async {
      final h = _harness(
        agentTypes: [
          const TaskAgentDefinition(
            name: 'task',
            description: 'restricted worker',
            systemPrompt: 'custom worker prompt',
            toolNames: {'read'},
          ),
          const TaskAgentDefinition(
            name: 'writer',
            description: 'writes files',
            systemPrompt: 'writer prompt',
            toolNames: {'read', 'write'},
          ),
        ],
      );
      await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'task': 'default job'},
            {'agent': 'writer', 'task': 'writer job'},
          ],
        },
        null,
        null,
      );
      expect(_toolNames(_contextFor(h.stream, 'default job')), ['read']);
      expect(_toolNames(_contextFor(h.stream, 'writer job')), [
        'read',
        'write',
      ]);
      expect(
        _contextFor(h.stream, 'default job').systemPrompt,
        startsWith('custom worker prompt'),
      );
    });

    test('the description lists available agents', () {
      final h = _harness();
      expect(h.tool.description, contains('### task'));
      expect(h.tool.description, contains('### explore (READ-ONLY)'));
      expect(h.tool.description, contains('### review (READ-ONLY)'));
    });
  });

  group('schema validation', () {
    TaskExecutor executor(_ScriptedStream stream, AgentOutputStore store) {
      return TaskExecutor(
        childTools: _pool(),
        streamFunction: () => stream.call,
        model: () => _model,
        registry: TaskAgentRegistry(),
        semaphore: Semaphore(0),
        store: store,
      );
    }

    test('valid output passes and is stored as the typed object', () async {
      final stream = _ScriptedStream([
        (
          match: 'structured job',
          turns: [
            _textTurn(
              'Here you go:\n```json\n{"summary": "s", "findings": [{"path": "a.dart"}]}\n```',
            ),
          ],
        ),
      ]);
      final store = AgentOutputStore();
      final result = await executor(stream, store).runSpawn(
        item: const TaskItem(
          task: 'structured job',
          outputSchema: _findingsSchema,
        ),
        index: 0,
        context: 'ctx',
      );
      expect(result.status, TaskSpawnStatus.completed);
      expect(result.structuredOutput!.status, StructuredValidationStatus.valid);
      expect(result.error, isNull);
      // The fenced JSON was extracted; the store holds the typed object, so
      // its fields are agent://-addressable.
      expect(store.get('Task'), contains('"summary": "s"'));
      final resolution = resolveAgentUrl('agent://Task/findings.0.path', store);
      expect(resolution.content, '"a.dart"');
    });

    test('invalid output gets ONE fix retry with the issue list', () async {
      final stream = _ScriptedStream([
        (match: 'structured job', turns: [_textTurn('{"findings": []}')]),
        (
          match: 'failed schema validation',
          turns: [_textTurn('{"summary": "fixed", "findings": []}')],
        ),
      ]);
      final store = AgentOutputStore();
      final result = await executor(stream, store).runSpawn(
        item: const TaskItem(
          task: 'structured job',
          outputSchema: _findingsSchema,
        ),
        index: 0,
        context: 'ctx',
      );
      expect(result.status, TaskSpawnStatus.completed);
      expect(result.structuredOutput!.status, StructuredValidationStatus.valid);
      expect(stream.calls, 2);
      final fixMessage = _ScriptedStream.lastUserText(stream.contexts[1]);
      expect(fixMessage, contains('failed schema validation'));
      expect(fixMessage, contains('summary: missing required parameter'));
      expect(fixMessage, contains('only retry'));
    });

    test('output invalid after the retry becomes an error entry', () async {
      final stream = _ScriptedStream([
        (match: 'structured job', turns: [_textTurn('{"findings": []}')]),
        (
          match: 'failed schema validation',
          turns: [_textTurn('{"summary": 42, "findings": "nope"}')],
        ),
      ]);
      final store = AgentOutputStore();
      final result = await executor(stream, store).runSpawn(
        item: const TaskItem(
          task: 'structured job',
          outputSchema: _findingsSchema,
        ),
        index: 0,
        context: 'ctx',
      );
      expect(result.status, TaskSpawnStatus.failed);
      expect(result.exitCode, 1);
      expect(result.error, contains('schema_violation'));
      expect(
        result.structuredOutput!.status,
        StructuredValidationStatus.invalid,
      );
      expect(result.structuredOutput!.data, isNotNull);
      expect(stream.calls, 2); // exactly one retry, no more
    });

    test('a final message without JSON fails after one retry', () async {
      final stream = _ScriptedStream([
        (match: 'structured job', turns: [_textTurn('no json at all')]),
        (match: 'failed schema validation', turns: [_textTurn('still none')]),
      ]);
      final store = AgentOutputStore();
      final result = await executor(stream, store).runSpawn(
        item: const TaskItem(
          task: 'structured job',
          outputSchema: _findingsSchema,
        ),
        index: 0,
        context: 'ctx',
      );
      expect(result.status, TaskSpawnStatus.failed);
      expect(result.error, contains('no JSON document'));
    });

    test('outputSchema true accepts any JSON document', () async {
      final stream = _ScriptedStream([
        (match: 'structured job', turns: [_textTurn('[1, 2, 3]')]),
      ]);
      final store = AgentOutputStore();
      final result = await executor(stream, store).runSpawn(
        item: const TaskItem(task: 'structured job', outputSchema: true),
        index: 0,
        context: 'ctx',
      );
      expect(result.status, TaskSpawnStatus.completed);
      expect(result.structuredOutput!.status, StructuredValidationStatus.valid);
      expect(result.structuredOutput!.data, [1, 2, 3]);
    });

    test('an unusable schema is reported unvalidated, not failed', () async {
      final stream = _ScriptedStream([
        (match: 'structured job', turns: [_textTurn('free text')]),
      ]);
      final store = AgentOutputStore();
      final result = await executor(stream, store).runSpawn(
        item: const TaskItem(task: 'structured job', outputSchema: 'bogus'),
        index: 0,
        context: 'ctx',
      );
      expect(result.status, TaskSpawnStatus.completed);
      expect(
        result.structuredOutput!.status,
        StructuredValidationStatus.unavailable,
      );
    });

    test('the schema instructions land in the child prompt', () async {
      final stream = _ScriptedStream();
      final store = AgentOutputStore();
      await executor(stream, store).runSpawn(
        item: const TaskItem(
          task: 'structured job',
          outputSchema: _findingsSchema,
        ),
        index: 0,
        context: 'ctx',
      );
      // The default 'done' answer is not JSON, so a fix retry follows; the
      // FIRST prompt carries the assignment and the schema instructions.
      final prompt = _ScriptedStream.lastUserText(stream.contexts.first);
      expect(prompt, contains('structured job'));
      expect(prompt, contains('JSON Schema'));
    });
  });

  group('background execution', () {
    _Harness gatedHarness(Map<String, Completer<void>> gates) {
      AssistantMessageEventStream gated(
        Model model,
        Context context, {
        CancelToken? cancelToken,
      }) {
        final stream = AssistantMessageEventStream();
        final text = _ScriptedStream.lastUserText(context);
        final key = gates.keys.firstWhere(
          (k) => text.contains(k),
          orElse: () => '',
        );
        var gate = gates[key];
        gate ??= Completer<void>()..complete();
        unawaited(
          gate.future.then((_) {
            for (final event in _textTurn('finished $key')) {
              stream.push(event);
            }
            stream.end();
          }),
        );
        // Providers surface aborts as error events (the errors-as-events
        // contract); the loop cannot end a stream that never terminates.
        unawaited(
          cancelToken?.onCancel.then((_) {
                stream.push(
                  ErrorEvent(
                    reason: StopReason.aborted,
                    error: _assistant(
                      stopReason: StopReason.aborted,
                      errorMessage: 'cancelled by caller',
                    ),
                  ),
                );
                stream.end();
              }) ??
              Future<void>.value(),
        );
        return stream;
      }

      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => gated,
        model: () => _model,
      );
      return _Harness(taskTool(config: config), config, _ScriptedStream());
    }

    test(
      'jobs are returned immediately and settle into typed results',
      () async {
        final gates = {'job a': Completer<void>(), 'job b': Completer<void>()};
        final h = gatedHarness(gates);
        final completed = <TaskJob>[];
        final sub = h.config.jobManager.completions.listen(completed.add);

        final result = await h.tool.execute(
          {
            'context': 'ctx',
            'background': true,
            'tasks': [
              {'name': 'A', 'task': 'job a'},
              {'name': 'B', 'agent': 'explore', 'task': 'job b'},
            ],
          },
          null,
          null,
        );

        // The call returned without waiting for the (still closed) gates.
        final text = _resultText(result);
        expect(
          text,
          contains('Spawned 2 background agents using task, explore'),
        );
        expect(text, contains('- `A` (task, job `A`)'));
        expect(text, contains('- `B` (explore, job `B`)'));

        await pumpEventQueue();
        expect(h.config.jobManager.job('A')!.status, TaskJobStatus.running);
        expect(h.config.jobManager.job('B')!.status, TaskJobStatus.running);
        expect(h.config.outputs.availableIds, isEmpty);

        gates['job a']!.complete();
        gates['job b']!.complete();
        await h.config.jobManager.settled;

        expect(h.config.jobManager.job('A')!.status, TaskJobStatus.completed);
        expect(h.config.jobManager.job('B')!.status, TaskJobStatus.completed);
        expect(
          h.config.jobManager.job('A')!.result!.status,
          TaskSpawnStatus.completed,
        );
        expect(h.config.outputs.get('A'), 'finished job a');
        expect(h.config.outputs.get('B'), 'finished job b');
        // Broadcast completion events are delivered asynchronously.
        await pumpEventQueue();
        expect(completed.map((j) => j.id), containsAll(<String>['A', 'B']));
        await sub.cancel();
      },
    );

    test('starts fires when a job registers, before it settles', () async {
      final gates = {'job a': Completer<void>()};
      final h = gatedHarness(gates);
      final started = <TaskJob>[];
      final sub = h.config.jobManager.starts.listen(started.add);

      final result = await h.tool.execute(
        {
          'context': 'ctx',
          'background': true,
          'tasks': [
            {'name': 'A', 'task': 'job a'},
          ],
        },
        null,
        null,
      );
      expect(_resultText(result), contains('Spawned 1 background agent'));
      await pumpEventQueue();
      // The start event precedes any completion (the gate is still closed).
      expect([for (final j in started) j.id], ['A']);
      expect(h.config.jobManager.job('A')!.status, TaskJobStatus.running);

      gates['job a']!.complete();
      await h.config.jobManager.settled;
      await pumpEventQueue();
      expect([for (final j in started) j.id], ['A']); // no duplicate on settle
      await sub.cancel();
    });

    test(
      'a settled failed child marks its job failed, not the batch',
      () async {
        final gates = {'job a': Completer<void>()};
        final h = gatedHarness(gates);
        await h.tool.execute(
          {
            'context': 'ctx',
            'background': true,
            'tasks': [
              {'name': 'A', 'task': 'job a', 'outputSchema': _findingsSchema},
            ],
          },
          null,
          null,
        );
        gates['job a']!.complete();
        // The child answers 'finished job a' (no JSON) twice: initial + retry.
        await h.config.jobManager.settled;
        expect(h.config.jobManager.job('A')!.status, TaskJobStatus.failed);
        expect(
          h.config.jobManager.job('A')!.result!.error,
          contains('schema_violation'),
        );
      },
    );

    test('cancelling a job aborts its child', () async {
      final gates = {'job a': Completer<void>()};
      final h = gatedHarness(gates);
      await h.tool.execute(
        {
          'context': 'ctx',
          'background': true,
          'tasks': [
            {'name': 'A', 'task': 'job a'},
          ],
        },
        null,
        null,
      );
      await pumpEventQueue();
      h.config.jobManager.job('A')!.cancel();
      // The gated stream never completes; cancellation alone must settle.
      await h.config.jobManager.settled;
      expect(h.config.jobManager.job('A')!.status, TaskJobStatus.aborted);
    });

    test('defaultBackground comes from the config', () async {
      final gates = {'job a': Completer<void>()};
      AssistantMessageEventStream gated(
        Model model,
        Context context, {
        CancelToken? cancelToken,
      }) {
        final stream = AssistantMessageEventStream();
        gates['job a']!.future.then((_) {
          for (final event in _textTurn('done')) {
            stream.push(event);
          }
          stream.end();
        });
        return stream;
      }

      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => gated,
        model: () => _model,
        defaultBackground: true,
      );
      final tool = taskTool(config: config);
      final result = await tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'name': 'A', 'task': 'job a'},
          ],
        },
        null,
        null,
      );
      expect(_resultText(result), contains('Spawned 1 background agent'));
      gates['job a']!.complete();
      await config.jobManager.settled;
      expect(config.jobManager.job('A')!.status, TaskJobStatus.completed);
    });
  });

  group('cancellation', () {
    _Harness cancelAwareHarness({
      int maxConcurrent = defaultTaskMaxConcurrent,
    }) {
      AssistantMessageEventStream cancelAware(
        Model model,
        Context context, {
        CancelToken? cancelToken,
      }) {
        final stream = AssistantMessageEventStream();
        stream.push(StartEvent(partial: _assistant()));
        unawaited(
          cancelToken?.onCancel.then((_) {
                stream.push(
                  ErrorEvent(
                    reason: StopReason.aborted,
                    error: _assistant(
                      stopReason: StopReason.aborted,
                      errorMessage: 'cancelled by caller',
                    ),
                  ),
                );
                stream.end();
              }) ??
              Future<void>.value(),
        );
        return stream;
      }

      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => cancelAware,
        model: () => _model,
        maxConcurrent: maxConcurrent,
      );
      return _Harness(taskTool(config: config), config, _ScriptedStream());
    }

    test('cancelling the parent token aborts in-flight children', () async {
      final h = cancelAwareHarness();
      final source = CancelTokenSource();
      final future = h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'name': 'A', 'task': 'job a'},
            {'name': 'B', 'task': 'job b'},
          ],
        },
        source.token,
        null,
      );
      await pumpEventQueue(); // both children start (semaphore is unbounded)
      source.cancel();
      final result = await future;
      final text = _resultText(result);
      expect(text, contains('## A (task) — aborted'));
      expect(text, contains('## B (task) — aborted'));
      expect(text, contains('— 2 failed'));
    });

    test('queued items abort at the semaphore without running', () async {
      final h = cancelAwareHarness(maxConcurrent: 1);
      final source = CancelTokenSource();
      final future = h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'name': 'A', 'task': 'job a'},
            {'name': 'B', 'task': 'job b'},
          ],
        },
        source.token,
        null,
      );
      await pumpEventQueue(); // A starts; B waits on the semaphore
      source.cancel();
      final result = await future;
      final text = _resultText(result);
      expect(text, contains('## A (task) — aborted'));
      expect(text, contains('## B (task) — aborted'));
      // B never reached a model call.
      expect(h.config.outputs.availableIds, isEmpty);
    });

    test('a pre-cancelled token yields aborted entries only', () async {
      final h = cancelAwareHarness();
      final source = CancelTokenSource()..cancel();
      final result = await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'name': 'A', 'task': 'job a'},
          ],
        },
        source.token,
        null,
      );
      expect(_resultText(result), contains('## A (task) — aborted'));
    });
  });

  group('model roles', () {
    ModelRolesResolver resolver(_ScriptedStream smolStream) {
      return ModelRolesResolver(
        config: ModelRolesConfig(
          roles: const {
            smolModelRole: [
              ModelRef(
                provider: 'anthropic',
                modelId: 'test-haiku',
                // gh-2423: every child prompt carries the working-set and
                // context-hygiene includes (≈1k tokens), so the role's
                // window must clear the prompt for the guard to send.
                contextWindow: 4000,
                maxTokens: 128,
              ),
            ],
          },
        ),
        secrets: const {'ANTHROPIC_API_KEY': 'test-key'},
        streamFactory: (kind, apiKey) => smolStream.call,
      );
    }

    test('explore runs on the smol role when configured', () async {
      final smolStream = _ScriptedStream([
        (match: 'scout it', turns: [_textTurn('findings')]),
      ]);
      final parentStream = _ScriptedStream([
        (match: 'work it', turns: [_textTurn('worked')]),
      ]);
      final h = _harness(
        stream: parentStream,
        rolesResolver: resolver(smolStream),
      );
      await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'agent': 'explore', 'task': 'scout it'},
            {'task': 'work it'},
          ],
        },
        null,
        null,
      );
      expect(smolStream.calls, 1);
      expect(smolStream.models.single.id, 'test-haiku');
      expect(parentStream.calls, 1);
      expect(parentStream.models.single.id, _model.id);
    });

    test('an unconfigured smol role falls back to the parent wiring', () async {
      final parentStream = _ScriptedStream();
      final emptyResolver = ModelRolesResolver(
        config: ModelRolesConfig(roles: const {}),
        secrets: const {},
        streamFactory: (kind, apiKey) =>
            throw StateError('no stream without keys'),
      );
      final h = _harness(stream: parentStream, rolesResolver: emptyResolver);
      await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'agent': 'explore', 'task': 'scout it'},
          ],
        },
        null,
        null,
      );
      expect(parentStream.calls, 1);
      expect(parentStream.models.single.id, _model.id);
    });

    test(
      'an uncredentialed smol role falls back to the parent wiring',
      () async {
        final parentStream = _ScriptedStream([
          (match: 'scout it', turns: [_textTurn('findings')]),
        ]);
        final broken = ModelRolesResolver(
          config: ModelRolesConfig(
            roles: {
              smolModelRole: [
                ModelRef(
                  provider: 'anthropic',
                  modelId: 'test-haiku',
                  contextWindow: 4000,
                  maxTokens: 128,
                ),
              ],
            },
          ),
          secrets: const {},
        );
        final h = _harness(stream: parentStream, rolesResolver: broken);
        await h.tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'agent': 'explore', 'task': 'scout it'},
            ],
          },
          null,
          null,
        );
        expect(parentStream.calls, 1);
        expect(parentStream.models.single.id, _model.id);
      },
    );

    test('a no-role item runs on the subagent role when configured', () async {
      final subagentStream = _ScriptedStream([
        (match: 'delegate it', turns: [_textTurn('delegated')]),
      ]);
      final parentStream = _ScriptedStream([
        (match: 'local it', turns: [_textTurn('local')]),
      ]);
      final subagentResolver = ModelRolesResolver(
        config: ModelRolesConfig(
          roles: const {
            subagentModelRole: [
              ModelRef(
                provider: 'anthropic',
                modelId: 'test-cheap',
                contextWindow: 4000,
                maxTokens: 128,
              ),
            ],
          },
        ),
        secrets: const {'ANTHROPIC_API_KEY': 'test-key'},
        streamFactory: (kind, apiKey) => subagentStream.call,
      );
      final h = _harness(stream: parentStream, rolesResolver: subagentResolver);
      await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'task': 'delegate it'},
            {'name': 'local', 'task': 'local it'},
          ],
        },
        null,
        null,
      );
      // Both no-specialist items resolve through the subagent role.
      expect(subagentStream.calls, 2);
      expect(subagentStream.models.every((m) => m.id == 'test-cheap'), isTrue);
      expect(parentStream.calls, 0);
    });

    test('explore keeps smol precedence over the subagent role', () async {
      final smolStream = _ScriptedStream([
        (match: 'scout it', turns: [_textTurn('findings')]),
      ]);
      final subagentStream = _ScriptedStream([
        (match: 'delegate it', turns: [_textTurn('delegated')]),
      ]);
      final dualResolver = ModelRolesResolver(
        config: ModelRolesConfig(
          roles: const {
            smolModelRole: [
              ModelRef(
                provider: 'anthropic',
                modelId: 'test-haiku',
                contextWindow: 4000,
                maxTokens: 128,
              ),
            ],
            subagentModelRole: [
              ModelRef(
                provider: 'openrouter',
                modelId: 'test-cheap',
                contextWindow: 4000,
                maxTokens: 128,
              ),
            ],
          },
        ),
        secrets: const {
          'ANTHROPIC_API_KEY': 'test-key',
          'OPENROUTER_API_KEY': 'test-key-2',
        },
        streamFactory: (kind, apiKey) =>
            kind == 'anthropic' ? smolStream.call : subagentStream.call,
      );
      final h = _harness(stream: subagentStream, rolesResolver: dualResolver);
      await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'agent': 'explore', 'task': 'scout it'},
            {'task': 'delegate it'},
          ],
        },
        null,
        null,
      );
      // explore → smol, the no-role item → subagent.
      expect(smolStream.calls, 1);
      expect(smolStream.models.single.id, 'test-haiku');
      expect(subagentStream.calls, 1);
      expect(subagentStream.models.single.id, 'test-cheap');
    });

    test(
      'an unconfigured subagent role falls back to the parent wiring',
      () async {
        final parentStream = _ScriptedStream();
        final emptyResolver = ModelRolesResolver(
          config: ModelRolesConfig(roles: const {}),
          secrets: const {},
          streamFactory: (kind, apiKey) =>
              throw StateError('no stream without keys'),
        );
        final h = _harness(stream: parentStream, rolesResolver: emptyResolver);
        await h.tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'task': 'delegate it'},
            ],
          },
          null,
          null,
        );
        expect(parentStream.calls, 1);
        expect(parentStream.models.single.id, _model.id);
      },
    );

    test('an explore child inherits the parent cap when its role only '
        'inherits default (#302)', () async {
      final parentStream = _ScriptedStream();
      // Only the default chain is configured: smol would ride it, but the
      // child must keep the parent's LIVE model — its runtime-resolved
      // output cap — not the chain entry's rebuilt one (maxTokens 128).
      final defaultOnlyResolver = ModelRolesResolver(
        config: ModelRolesConfig(
          roles: {
            defaultModelRole: [
              ModelRef(
                provider: 'anthropic',
                modelId: 'test-main',
                contextWindow: 4000,
                maxTokens: 128,
              ),
            ],
          },
        ),
        secrets: const {'ANTHROPIC_API_KEY': 'test-key'},
        streamFactory: (kind, apiKey) => parentStream.call,
      );
      const parentModel = Model(
        id: 'parent-model',
        api: 'test-api',
        provider: 'test-provider',
        baseUrl: 'https://example.test',
        contextWindow: 100000,
        maxTokens: 64000,
      );
      final h = _harness(
        stream: parentStream,
        rolesResolver: defaultOnlyResolver,
        model: parentModel,
      );
      await h.tool.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'agent': 'explore', 'task': 'scout it'},
          ],
        },
        null,
        null,
      );
      expect(parentStream.calls, 1);
      expect(parentStream.models.single.id, 'parent-model');
      expect(parentStream.models.single.maxTokens, 64000);
    });
  });

  group('call validation', () {
    test('rejects an empty context', () async {
      final h = _harness();
      expect(
        () => h.tool.execute(
          {
            'context': '  ',
            'tasks': [
              {'task': 'job'},
            ],
          },
          null,
          null,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('context'),
          ),
        ),
      );
    });

    test('rejects an empty batch', () async {
      final h = _harness();
      expect(
        () => h.tool.execute(
          {'context': 'ctx', 'tasks': <Object?>[]},
          null,
          null,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('at least one'),
          ),
        ),
      );
    });

    test('rejects an item without a task', () async {
      final h = _harness();
      expect(
        () => h.tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'task': '   '},
            ],
          },
          null,
          null,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('tasks[0].task'),
          ),
        ),
      );
    });

    test('rejects duplicate names case-insensitively', () async {
      final h = _harness();
      expect(
        () => h.tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'name': 'Dup', 'task': 'job a'},
              {'name': 'dup', 'task': 'job b'},
            ],
          },
          null,
          null,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('duplicate'),
          ),
        ),
      );
    });

    test('rejects an unknown agent type listing the available ones', () async {
      final h = _harness();
      expect(
        () => h.tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'agent': 'nope', 'task': 'job a'},
            ],
          },
          null,
          null,
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            allOf(contains('Unknown agent type "nope"'), contains('explore')),
          ),
        ),
      );
    });
  });

  group('steer-yield to background', () {
    test('a blocking task moves still-running children to background jobs '
        'untouched; completions still arrive via the job manager', () async {
      final childStream = _GatedChildStream();
      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => childStream.call,
        model: () => _model,
      );
      final tool = taskTool(config: config);
      final yieldSource = CancelTokenSource();

      final resultFuture = runZoned(
        () => tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'name': 'Long', 'task': 'long job'},
            ],
          },
          null,
          null,
        ),
        zoneValues: {yieldTokenZoneKey: yieldSource.token},
      );

      // Let the child spawn start, then yield.
      while (childStream.calls == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      yieldSource.cancel();

      final result = await resultFuture;
      final text = _resultText(result);
      expect(text, contains('Moved 1 still-running agent'));
      expect(text, contains('NOT aborted'));
      expect(text, contains('`Long`'));

      // The job is registered and still running (the child hangs).
      final job = config.jobManager.job('Long');
      expect(job, isNotNull);
      expect(job!.status, TaskJobStatus.running);

      // The child later finishes on its own → the job settles and the
      // completion event fires (the host injects it as an async result).
      final completion = config.jobManager.completions.first;
      childStream.release.complete();
      final settled = await completion;
      expect(settled.id, 'Long');
      expect(settled.status, TaskJobStatus.completed);
      expect(settled.result!.output, contains('child done'));
    });

    test('task_cancel on a yield-CONVERTED job aborts its LIVE inline child, '
        'too (issue #332)', () async {
      // The yield moves still-running blocking children under job ids
      // whose cancel token never reached the child — cancelling the job
      // must also abort the inline runner, or the job record lies
      // 'cancelled' over a running child.
      final childStream = _GatedChildStream();
      final manager = SubagentManager(parentSessionId: 'p');
      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => childStream.call,
        model: () => _model,
        subagentManager: manager,
      );
      final tool = taskTool(config: config);
      final cancelTool = subagentMonitoringTools(
        manager: manager,
        jobs: config.jobManager,
        executor: config.executor,
      ).firstWhere((t) => t.name == 'task_cancel');
      final yieldSource = CancelTokenSource();

      final resultFuture = runZoned(
        () => tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'name': 'Long', 'task': 'long job'},
            ],
          },
          null,
          null,
        ),
        zoneValues: {yieldTokenZoneKey: yieldSource.token},
      );
      while (childStream.calls == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      yieldSource.cancel();
      final result = await resultFuture;
      expect(_resultText(result), contains('Moved 1 still-running agent'));

      final job = config.jobManager.job('Long')!;
      expect(job.status, TaskJobStatus.running);
      expect(config.executor.isInFlight('Long'), isTrue);

      final cancelResult = await cancelTool.execute({'id': 'Long'}, null, null);
      expect(_resultText(cancelResult), 'cancelled job Long');

      // The LIVE inline child aborts, so the job record and the
      // registry row both settle aborted — nothing keeps running.
      await job.settled;
      expect(job.status, TaskJobStatus.aborted);
      expect(manager['Long']!.status, SubagentStatus.aborted);
    });

    test('without a yield the blocking result is unchanged', () async {
      final h = _harness(
        rules: [
          (match: 'quick job', turns: [_textTurn('quick result')]),
        ],
      );
      final result = await runZoned(
        () => h.tool.execute(
          {
            'context': 'ctx',
            'tasks': [
              {'name': 'Quick', 'task': 'quick job'},
            ],
          },
          null,
          null,
        ),
        zoneValues: {yieldTokenZoneKey: CancelTokenSource().token},
      );
      final text = _resultText(result);
      expect(text, contains('1 subagent finished'));
      expect(text, contains('quick result'));
      // Nothing leaked into the background registry.
      expect(h.config.jobManager.jobs, isEmpty);
    });

    test('task_cancel aborts a running background job', () async {
      final childStream = _GatedChildStream();
      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => childStream.call,
        model: () => _model,
      );
      final spawn = taskTool(config: config);
      final cancelTool = subagentMonitoringTools(
        manager: SubagentManager(parentSessionId: 'p'),
        jobs: config.jobManager,
      ).firstWhere((t) => t.name == 'task_cancel');

      final result = await spawn.execute(
        {
          'context': 'ctx',
          'background': true,
          'tasks': [
            {'name': 'Bg', 'task': 'long job'},
          ],
        },
        null,
        null,
      );
      expect(_resultText(result), contains('Spawned 1 background'));
      while (childStream.calls == 0) {
        await Future<void>.delayed(Duration.zero);
      }

      final cancelResult = await cancelTool.execute({'id': 'Bg'}, null, null);
      expect(_resultText(cancelResult), 'cancelled job Bg');
      final job = config.jobManager.job('Bg')!;
      await job.settled;
      expect(job.status, TaskJobStatus.aborted);

      // A settled job reports its state instead of cancelling again.
      final again = await cancelTool.execute({'id': 'Bg'}, null, null);
      expect(_resultText(again), contains('already aborted'));
    });

    test('a parent steering interrupt does not cancel detached jobs', () async {
      final childStream = _GatedChildStream();
      final parent = CancelTokenSource();
      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => childStream.call,
        model: () => _model,
      );
      final spawn = taskTool(config: config);

      await spawn.execute(
        {
          'context': 'ctx',
          'background': true,
          'tasks': [
            {'name': 'Bg', 'task': 'long job'},
          ],
        },
        parent.token,
        null,
      );
      while (childStream.calls == 0) {
        await Future<void>.delayed(Duration.zero);
      }

      parent.cancel(SteeringInterruptFire('shell notice arrived'));
      await Future<void>.delayed(Duration.zero);
      final job = config.jobManager.job('Bg')!;
      expect(job.status, TaskJobStatus.running);

      childStream.release.complete();
      await job.settled;
      expect(job.status, TaskJobStatus.completed);
    });

    test('a real parent abort still cancels detached jobs', () async {
      final childStream = _GatedChildStream();
      final parent = CancelTokenSource();
      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => childStream.call,
        model: () => _model,
      );
      final spawn = taskTool(config: config);

      await spawn.execute(
        {
          'context': 'ctx',
          'background': true,
          'tasks': [
            {'name': 'Bg', 'task': 'long job'},
          ],
        },
        parent.token,
        null,
      );
      while (childStream.calls == 0) {
        await Future<void>.delayed(Duration.zero);
      }

      parent.cancel();
      final job = config.jobManager.job('Bg')!;
      await job.settled;
      expect(job.status, TaskJobStatus.aborted);
    });

    test('task_cancel tombstones an orphaned registry row with no live runner '
        '(issue #332)', () async {
      // A child interrupted before its first request: the registry row
      // says running, but the runner died with the previous host process
      // — the job registry has no such job.
      final manager = SubagentManager(parentSessionId: 'p');
      await manager.register(
        id: 'Task-18',
        name: 'Task-18',
        agentType: 'task',
        task: 'never ran',
      );
      await manager.update('Task-18', status: SubagentStatus.running);

      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => throw UnimplementedError(),
        model: () => _model,
      );
      final cancelTool = subagentMonitoringTools(
        manager: manager,
        jobs: config.jobManager,
      ).firstWhere((t) => t.name == 'task_cancel');

      final result = await cancelTool.execute({'id': 'Task-18'}, null, null);
      final text = _resultText(result);
      expect(text, contains('Task-18'));
      expect(text, contains('aborted'));

      // The registry row is terminal now — no more zombie 'running'.
      final handle = manager['Task-18']!;
      expect(handle.isTerminal, isTrue);
      expect(handle.status, SubagentStatus.aborted);
      expect(handle.error, isNotNull);
      expect(handle.statusLine, contains('aborted'));

      // A repeat cancel reports the settled state instead of erroring.
      final again = await cancelTool.execute({'id': 'Task-18'}, null, null);
      expect(_resultText(again), contains('already aborted'));

      // Unknown ids still error honestly.
      final unknown = await cancelTool.execute({'id': 'nope'}, null, null);
      expect(_resultText(unknown), contains('no background job'));
    });

    test('task_cancel aborts a LIVE blocking child — no false tombstone, '
        'steering stays open (issue #332)', () async {
      // Blocking-batch children run inline: NO TaskJob exists for them
      // by design. The cancel fallback must consult the executor's
      // in-flight set and abort the live child — tombstoning here would
      // lie 'aborted' over a RUNNING child and lock steering out.
      final childStream = _GatedChildStream();
      final manager = SubagentManager(parentSessionId: 'p');
      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => childStream.call,
        model: () => _model,
        subagentManager: manager,
      );
      final spawn = taskTool(config: config);
      final cancelTool = subagentMonitoringTools(
        manager: manager,
        jobs: config.jobManager,
        executor: config.executor,
      ).firstWhere((t) => t.name == 'task_cancel');

      final spawnFuture = spawn.execute(
        {
          'context': 'ctx',
          'tasks': [
            {'name': 'Blocky', 'task': 'long job'},
          ],
        },
        null,
        null,
      );
      while (childStream.calls == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(config.executor.isInFlight('Blocky'), isTrue);

      // While the child is LIVE it stays steerable: messages queue for
      // delivery at its next turn boundary (a false tombstone would
      // have flipped the row to aborted, which refuses messages).
      await manager.enqueueMessage(
        'Blocky',
        SubagentMessage(
          fromId: 'main',
          text: 'focus on the cache layer',
          sentAt: '2026-09-14T10:00:00Z',
        ),
      );

      final cancelResult = await cancelTool.execute(
        {'id': 'Blocky'},
        null,
        null,
      );
      final cancelText = _resultText(cancelResult);
      expect(cancelText, contains('cancel requested'));
      expect(cancelText, isNot(contains('tombstoned')));

      // The child settles through its NORMAL run path — the batch result
      // reports the aborted entry, and the registry row carries the
      // run's own error, never the tombstone's 'no live runner'.
      final result = _resultText(await spawnFuture);
      expect(result, contains('aborted'));
      final handle = manager['Blocky']!;
      expect(handle.status, SubagentStatus.aborted);
      expect(handle.error, contains('aborted'));
      expect(handle.error, isNot(contains('no live runner')));

      // Once settled (for real), a repeat cancel reports the state.
      final again = await cancelTool.execute({'id': 'Blocky'}, null, null);
      expect(_resultText(again), contains('already aborted'));
    });

    test('task_cancel on a settled background job stands its child down — '
        'queued mail undelivered, no wake resurrection (gh-2761)', () async {
      final manager = SubagentManager(parentSessionId: 'p');
      final config = TaskToolConfig(
        childTools: _pool(),
        streamFunction: () => _ScriptedStream([
          (match: 'long job', turns: [_textTurn('finished the job')]),
        ]).call,
        model: () => _model,
        subagentManager: manager,
      );
      final spawn = taskTool(config: config);
      final cancelTool = subagentMonitoringTools(
        manager: manager,
        jobs: config.jobManager,
      ).firstWhere((t) => t.name == 'task_cancel');

      final result = await spawn.execute(
        {
          'context': 'ctx',
          'background': true,
          'tasks': [
            {'name': 'Bg', 'task': 'long job'},
          ],
        },
        null,
        null,
      );
      expect(_resultText(result), contains('Spawned 1 background'));
      await config.jobManager.settled;
      expect(config.jobManager.job('Bg')!.status, TaskJobStatus.completed);
      expect(manager['Bg']!.status, SubagentStatus.completed);

      // A round-1 review lands after the child settled — the zombie
      // shape: every wake sweep tick would resume the child from now on.
      await manager.enqueueMessage(
        'Bg',
        SubagentMessage(
          fromId: 'main',
          text: 'review round 1',
          sentAt: '2026-01-01T00:00:00Z',
        ),
      );
      var wakes = 0;
      manager.wakeChild = (id) async => wakes++;

      // Pre-fix this returned "job Bg already completed" and the mail
      // kept resurrecting the child forever.
      final cancelResult = await cancelTool.execute({'id': 'Bg'}, null, null);
      final text = _resultText(cancelResult);
      expect(text, contains('stood down'));
      expect(text, contains('Bg'));

      final handle = manager['Bg']!;
      expect(handle.status, SubagentStatus.aborted);
      expect(handle.error, contains('stood down'));
      // The queued mail is undelivered — nothing left to wake it.
      expect(handle.pendingMessages, isEmpty);
      expect(await manager.wakeChildrenWithPendingMail(), 0);
      await Future<void>.delayed(Duration.zero);
      expect(wakes, 0);

      // A repeat cancel reports the settled stand-down.
      final again = await cancelTool.execute({'id': 'Bg'}, null, null);
      expect(_resultText(again), contains('already aborted'));
    });
  });
}

// ---------------------------------------------------------------------------
// Steer-yield: a blocking task converts still-running children to background
// jobs (untouched) when the loop's soft-yield token fires.
// ---------------------------------------------------------------------------

/// A child stream function that hangs until [release] completes, then answers
/// one text turn; honors the cancel token with an aborted end. Simulates a
/// long-running subagent.
final class _GatedChildStream {
  final release = Completer<void>();
  var calls = 0;

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    calls++;
    final stream = AssistantMessageEventStream();
    final empty = _assistant();
    final partial = _assistant(content: [TextContent(text: 'child done')]);
    stream.push(StartEvent(partial: empty));
    unawaited(
      release.future.then((_) {
        stream
          ..push(TextStartEvent(contentIndex: 0, partial: empty))
          ..push(
            TextDeltaEvent(
              contentIndex: 0,
              delta: 'child done',
              partial: partial,
            ),
          )
          ..push(DoneEvent(reason: StopReason.stop, message: partial))
          ..end();
      }),
    );
    cancelToken?.onCancel.then((_) {
      stream
        ..push(
          ErrorEvent(
            reason: StopReason.aborted,
            error: _assistant(
              stopReason: StopReason.aborted,
              errorMessage: 'aborted',
            ),
          ),
        )
        ..end();
    });
    return stream;
  }
}
