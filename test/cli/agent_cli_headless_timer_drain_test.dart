@TestOn('vm')
library;

/// gh-2496 — `schedule_message` in HEADLESS: an armed timer does NOT hold
/// the run. The gh-1459 drain (`_awaitHeadlessBackgroundJobs`) counts only
/// in-flight subagents and live background shell jobs; armed scheduled
/// timers are deliberately OUTSIDE the drain condition (a far-future timer
/// would pin a factory runner for the whole `headless.shellJobDrainMs`
/// ceiling), so the run exits after the final answer and the record
/// delivers on the NEXT process start (restart-survivable re-arm at boot).
///
/// P2 probe shape (run 46196474435): the agent arms a 20s timer, ends its
/// turn — headless prints the honest detach summary ("0 background jobs
/// detached · 1 timer armed") and EXITS, no in-run delivery. These tests
/// pin that documented exit behavior end-to-end (the exit code lands
/// well inside the timer's delay) and the tool-text contract: the
/// `schedule_message` description must state the headless semantics where
/// the agent can see them (exit-before-fire, delivery on next start, the
/// background-job alternative for in-run waits, against timers as a
/// polling mechanism in factory runs).

import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

const _probeText = 'TIMER_PROBE_PONG';
const _detachSummary =
    '0 background jobs detached (logs: .fah/bash_jobs/) · '
    '1 timer armed';

/// Two model calls: the schedule round, then the wrap-up text turn.
List<List<AssistantMessageEvent>> _probeTurns() => [
  toolTurn([
    ToolCall(
      id: 't1',
      name: 'schedule_message',
      arguments: const {'text': _probeText, 'delay': '20s'},
    ),
  ]),
  textTurn('probe timer armed — ending my turn'),
];

/// Every scheduled record still pending in the test messages root: a
/// record is removed from disk only after a successful delivery send, so
/// "still here" ⇔ "not delivered in this run".
Future<List<String>> _pendingRecordTexts(MemoryExecutionEnv env) async {
  final dir = '/sessions/${encodeSessionCwd('/work')}/messages/_scheduled';
  final texts = <String>[];
  final entries = (await env.listDir(dir)).valueOrNull ?? const [];
  for (final entry in entries) {
    if (entry.kind == FileKind.directory || !entry.path.endsWith('.json')) {
      continue;
    }
    final text = (await env.readTextFile(entry.path)).valueOrNull;
    if (text != null) texts.add(text);
  }
  return texts;
}

void main() {
  test(
    'P2 probe: an armed timer does not hold headless — prompt exit, "1 '
    'timer armed" summary, delivery only on a later run',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final io = SplitChannelCliIO();
      final turns = _probeTurns();
      final cli = AgentCli(
        config: AgentCliConfig(
          model: testModel,
          apiKey: '[REDACTED:Sensitive-Value]',
          env: env,
          sessionRoot: '/sessions',
          providerKind: 'openai-completions',
          headlessRun: true,
          approvalMode: ApprovalMode.yolo,
        ),
        io: io,
        streamFunction: (model, context, {cancelToken}) {
          final stream = AssistantMessageEventStream();
          for (final event in turns.removeAt(0)) {
            stream.push(event);
          }
          stream.end();
          return stream;
        },
      );

      final sw = Stopwatch()..start();
      final code = await cli.runHeadless('arm the 20s timer probe');
      sw.stop();

      expect(code, 0);
      // The 20s timer must NOT hold the run: the exit lands well inside
      // the delay (a drain-waiting semantics would stall ≥ 20s, or to the
      // 30-min drain ceiling for a far-future timer).
      expect(
        sw.elapsed,
        lessThan(const Duration(seconds: 15)),
        reason: 'the run must exit before the 20s timer fires',
      );
      // The honest detach summary names the armed timer — diagnostics
      // channel (stderr), never the pipeable primary stream.
      expect(io.diag.toString(), contains(_detachSummary));
      expect(io.out.toString(), contains('probe timer armed'));
      expect(io.out.toString(), isNot(contains(_probeText)));
      // No in-run delivery: the pending record is still on disk, waiting
      // for the NEXT process start's re-arm (agent_cli.dart boot).
      final pending = await _pendingRecordTexts(env);
      expect(pending, hasLength(1));
      expect(pending.single, contains(_probeText));
    },
  );

  test(
    'the schedule_message tool text states the headless semantics '
    '(gh-2496): may exit before the timer fires, delivery on next start, '
    'background jobs for in-run waits, no timer polling in factory runs',
    () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final io = SplitChannelCliIO();
      final turns = _probeTurns();
      Tool? scheduleTool;
      final cli = AgentCli(
        config: AgentCliConfig(
          model: testModel,
          apiKey: '[REDACTED:Sensitive-Value]',
          env: env,
          sessionRoot: '/sessions',
          providerKind: 'openai-completions',
          headlessRun: true,
          approvalMode: ApprovalMode.yolo,
        ),
        io: io,
        streamFunction: (model, context, {cancelToken}) {
          scheduleTool ??= context.tools
              ?.where((t) => t.name == 'schedule_message')
              .firstOrNull;
          final stream = AssistantMessageEventStream();
          for (final event in turns.removeAt(0)) {
            stream.push(event);
          }
          stream.end();
          return stream;
        },
      );
      final code = await cli.runHeadless('arm the 20s timer probe');
      expect(code, 0);

      final description = scheduleTool!.description;
      // The headless exit semantics, named where the agent reads them.
      expect(description, contains('headless'));
      expect(description.toLowerCase(), contains('exit'));
      // Delivery-on-next-start (the restart-survivable leg).
      expect(description.toLowerCase(), contains('next run'));
      // The in-run wait alternative (the drain's actual waiter).
      expect(description.toLowerCase(), contains('background'));
      // Against timers as a polling mechanism in factory runs.
      expect(description.toLowerCase(), contains('poll'));
    },
  );
}
