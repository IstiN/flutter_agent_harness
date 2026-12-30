@TestOn('vm')
/// gh-2855 executor-level integration (IT-NOTICE-PATH / IT-REPLY-INLINE /
/// IT-NO-FS): a real TaskExecutor + SubagentManager driven by scripted
/// child runs, with the file-spill writer backed by a MemoryExecutionEnv —
/// the same wiring shape the CLI/app composition roots use.
library;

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
}) {
  return AssistantMessage(
    content: content,
    api: 'test-api',
    provider: 'test-provider',
    model: 'test-model',
    usage: Usage.zero,
    stopReason: stopReason,
    timestamp: DateTime.utc(2026),
  );
}

List<AssistantMessageEvent> _toolTurn(
  String toolName,
  Map<String, dynamic> args, {
  StopReason reason = StopReason.toolUse,
}) {
  final empty = _assistant();
  final call = ToolCall(id: 'call-1', name: toolName, arguments: args);
  final partial = _assistant(content: [call], stopReason: reason);
  return [
    StartEvent(partial: empty),
    ToolCallStartEvent(contentIndex: 0, partial: empty),
    ToolCallEndEvent(contentIndex: 0, toolCall: call, partial: partial),
    DoneEvent(reason: reason, message: partial),
  ];
}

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

typedef _Rule = ({String match, List<List<AssistantMessageEvent>> turns});

final class _ScriptedStream {
  _ScriptedStream([List<_Rule> rules = const []]) : _rules = List.of(rules);

  final List<_Rule> _rules;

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
    final text = lastUserText(context);
    for (final rule in _rules) {
      if (text.contains(rule.match) && rule.turns.isNotEmpty) {
        return _streamOf(rule.turns.removeAt(0));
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

final class _Harness {
  _Harness(this.tool, this.config, this.env);

  final AgentTool tool;
  final TaskToolConfig config;
  final MemoryExecutionEnv env;
}

Future<_Harness> _harness({
  List<_Rule> rules = const [],
  int maxReplyChars = 200,
  String Function(String text)? deliverableRedactor,
  bool wireWriter = true,
  String sessionId = 'sess1',
}) async {
  final s = _ScriptedStream(rules);
  final env = MemoryExecutionEnv(cwd: '/work');
  final manager = SubagentManager(
    parentSessionId: 'p',
    maxReplyChars: maxReplyChars,
  );
  final config = TaskToolConfig(
    childTools: const [],
    streamFunction: () => s.call,
    model: () => _model,
    subagentManager: manager,
    deliverableRedactor: deliverableRedactor,
    deliverableFileWriter: wireWriter
        ? (content, outputId) =>
              writeDeliverableFile(env, sessionId, outputId, content)
        : null,
  );
  return _Harness(taskTool(config: config), config, env);
}

Future<TaskSingleResult> _spawnOne(_Harness h, String name, String task) {
  return h.config.executor.runSpawn(
    item: TaskItem(task: task, name: name),
    index: 0,
    context: 'ctx',
  );
}

void main() {
  group('IT-NOTICE-PATH: oversized reply spills to a real file', () {
    test(
      'file exists, envelope names the absolute path, read-back equals',
      () async {
        const secret = 'sk-live-canary-0123456789';
        final body = '${'the full report ' * 40} $secret tail';
        final h = await _harness(
          rules: [
            (
              match: 'write the report',
              turns: [
                _toolTurn('reply', {'message': body}),
              ],
            ),
          ],
          deliverableRedactor: (text) => text.replaceAll(secret, '***'),
        );
        final result = await _spawnOne(h, 'Researcher', 'write the report');

        expect(result.status, TaskSpawnStatus.completed);
        final deliverable = result.deliverables.single;
        expect(
          deliverable.filePath,
          isNotNull,
          reason: 'the env-backed writer wired a real file',
        );
        // The file exists under the canonical deliverables dir and holds
        // the full redacted text.
        final stored = await h.env.readTextFile(
          deliverableRelativePath('sess1', deliverable.outputId!),
        );
        expect(stored.valueOrNull, isNotNull);
        expect(stored.valueOrNull!, isNot(contains(secret)));
        expect(stored.valueOrNull!.length, deliverable.chars);
        // The parent-visible reply envelope names the absolute path.
        final envelope = result.reply!;
        expect(
          envelope.length,
          lessThanOrEqualTo(200),
          reason: 'the envelope fits the reply budget with the path in it',
        );
        expect(
          envelope,
          contains(
            '[full report: ${deliverable.filePath} '
            '(${deliverable.chars} chars, ${deliverable.bytes} bytes)]',
          ),
        );
        // The record line names the path too (render suffix).
        expect(
          deliverable.render(),
          contains('; full report: ${deliverable.filePath}'),
        );
      },
    );

    test('in-budget reply writes no file at all (IT-REPLY-INLINE)', () async {
      final h = await _harness(
        rules: [
          (
            match: 'small task',
            turns: [
              _toolTurn('reply', {'message': 'short and complete'}),
            ],
          ),
        ],
      );
      final result = await _spawnOne(h, 'Worker', 'small task');
      expect(result.status, TaskSpawnStatus.completed);
      expect(result.reply, 'short and complete');
      expect(result.deliverables, isEmpty);
      // No deliverables dir was created.
      final dir = await h.env.exists('.fah/deliverables/sess1');
      expect(dir.valueOrNull, anyOf(isFalse, isNull));
    });

    test(
      'no writer seam → truthful agent:// fallback, no path (IT-NO-FS)',
      () async {
        final h = await _harness(
          wireWriter: false,
          rules: [
            (
              match: 'write the report',
              turns: [
                _toolTurn('reply', {'message': 'the full report ' * 40}),
              ],
            ),
          ],
        );
        final result = await _spawnOne(h, 'Researcher', 'write the report');
        expect(result.status, TaskSpawnStatus.completed);
        expect(result.reply, contains('agent://'));
        expect(result.reply, isNot(contains('full report:')));
        expect(result.deliverables.single.filePath, isNull);
      },
    );
  });
}
