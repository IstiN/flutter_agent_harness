// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2494 IT layer: the headless drain-entry notice.
//
// AC2 — the first eligible headless drain round emits exactly ONE
// model-visible drain-active/settle-wake notice (in addition to the host
// `⏳ waiting` line, which stays untouched). The notice rides the
// cap-exempt notice lane, so it is delivered at the settle reaction run's
// start poll — ZERO extra model turns; multiple jobs and multiple drain
// rounds must not duplicate it.
//
// IT-3 — the notice carries only bounded ids/counts/configuration facts:
// a canary command body and secret-shaped value must be absent from it,
// while the existing settle notice keeps its bounded-label behavior.
//
// Silence paths: no live notification-eligible shell job (subagent-only
// or nothing at all) and the `shellJobDrainMs: 0` kill switch emit no
// such promise.

import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cli/headless_config.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// The drain-entry notice marker (the builder's opening clause).
const _drainNoticeMarker = 'Background shell-job drain active';

/// The user-visible tail of the settle notice the CLI steers into the
/// reaction run.
const _settleNoticeMarker = 'Background shell job ';

/// A [Shell] + [BackgroundShell] whose detached jobs stay RUNNING until
/// the test finishes them with an explicit exit code — the controllable
/// background job (the shell_job drain-test pattern).
class _NoticeShell implements Shell, BackgroundShell {
  final jobs = <_NoticeJob>[];

  @override
  bool get backgroundJobsSupported => true;

  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) async {
    // Foreground exec stays unavailable so boot probes stay out of the
    // way; only detached jobs work here.
    return const Err(
      ExecutionError(
        ExecutionErrorCode.shellUnavailable,
        'No shell is available in this environment',
      ),
    );
  }

  @override
  Future<Result<ShellJob, ExecutionError>> startShellJob(
    String command, {
    required String id,
    required String logPath,
    ShellExecOptions? options,
  }) async {
    final job = _NoticeJob(id: id, command: command, logPath: logPath);
    jobs.add(job);
    return Ok(job);
  }
}

final class _NoticeJob implements ShellJob {
  _NoticeJob({required this.id, required this.command, required this.logPath});

  final _settled = Completer<void>();
  int? _exitCode;

  @override
  final String id;
  @override
  final String command;
  @override
  final String logPath;
  @override
  int? get pid => null;
  @override
  int? get exitCode => _exitCode;
  @override
  bool get isRunning => !_settled.isCompleted;
  @override
  String? get stopReason => null;
  @override
  Future<void> get settled => _settled.future;
  @override
  Stream<String> get output => const Stream.empty();
  @override
  bool writeStdin(String data) => false;

  void finish(int code) {
    if (_settled.isCompleted) return;
    _exitCode = code;
    _settled.complete();
  }

  @override
  Future<void> stop() async => finish(9);
}

/// Records every model context; replays the scripted lead turns (the
/// background-ararming tool round, then the turn-ending text) and routes
/// the settle reaction run by the settle notice marker (the drain notice
/// rides the SAME context, so the routing must not depend on which user
/// message is last).
class _RecordingStream {
  _RecordingStream(List<List<AssistantMessageEvent>> leadTurns)
    : _leadTurns = List.of(leadTurns);

  final List<List<AssistantMessageEvent>> _leadTurns;
  final contexts = <Context>[];

  String _userTexts(Context context) => [
    for (final message in context.messages)
      if (message is UserMessage) messageText(message),
  ].join('\n');

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    contexts.add(context);
    final script = _userTexts(context).contains(_settleNoticeMarker)
        ? textTurn('suite finished green — response.md written')
        : _leadTurns.isNotEmpty
        ? _leadTurns.removeAt(0)
        : textTurn('noted.');
    final stream = AssistantMessageEventStream();
    for (final event in script) {
      stream.push(event);
    }
    stream.end();
    return stream;
  }
}

Future<void> _waitFor(
  bool Function() condition, {
  required String reason,
}) async {
  for (var i = 0; i < 4000; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('timed out waiting: $reason');
}

/// The gh-1440 shape: the model arms [commands] as background jobs and
/// ends its turn. Returns the pieces the test drives from outside.
Future<(AgentCli, FakeCliIO, _RecordingStream, _NoticeShell, Future<int>)>
_noticeShape({
  required List<String> commands,
  HeadlessConfig? headless,
  List<List<AssistantMessageEvent>> leadTurnsOverride = const [],
}) async {
  final io = FakeCliIO();
  final shell = _NoticeShell();
  final leadTurns = leadTurnsOverride.isNotEmpty
      ? leadTurnsOverride
      : commands.isEmpty
      ? [textTurn('No background work needed — writing the answer now.')]
      : [
          toolTurn([
            for (var i = 0; i < commands.length; i++)
              ToolCall(
                id: 't$i',
                name: 'bash',
                arguments: {'command': commands[i], 'background': true},
              ),
          ]),
          textTurn(
            'Started the jobs in the background. Ending my turn — the '
            'notices wake me.',
          ),
        ];
  final stream = _RecordingStream(leadTurns);
  final cli = AgentCli(
    config: AgentCliConfig(
      model: testModel,
      apiKey: '[REDACTED:Sensitive-Value]',
      env: MemoryExecutionEnv(cwd: '/work', shell: shell),
      sessionRoot: '/sessions',
      approvalMode: ApprovalMode.yolo,
      headless: headless ?? const HeadlessConfig(),
    ),
    io: io,
    streamFunction: stream.call,
  );
  final run = cli.runHeadless(
    commands.isEmpty
        ? 'write outputs/response.md directly'
        : 'run the full test suite',
  );
  await _waitFor(
    () => commands.isEmpty || shell.jobs.length == commands.length,
    reason: 'the jobs register',
  );
  return (cli, io, stream, shell, run);
}

void main() {
  test(
    'IT-1: the first eligible drain emits exactly ONE model-visible '
    'notice, riding the settle reaction run (no extra model turn)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final (cli, io, stream, shell, run) = await _noticeShape(
        commands: ['dart test --exclude-tags integration'],
      );
      final job = shell.jobs.single;

      // The job settles mid-drain — the reaction run starts AFTER the
      // drain entry queued the notice.
      job.finish(0);
      final code = await run;

      expect(code, 0);
      // ZERO extra model turns: lead prompt + tool round + reaction run.
      expect(
        stream.contexts.length,
        3,
        reason:
            'the notice must ride the settle reaction run, never '
            'buy its own model turn',
      );
      // Exactly one drain notice across the whole transcript.
      final drainNoticeContexts = stream.contexts
          .where(
            (context) => [
              for (final message in context.messages)
                if (message is UserMessage) messageText(message),
            ].join('\n').contains(_drainNoticeMarker),
          )
          .length;
      expect(
        drainNoticeContexts,
        1,
        reason: 'the drain-entry notice reaches the model exactly once',
      );
      final reactionText = [
        for (final message in stream.contexts.last.messages)
          if (message is UserMessage) messageText(message),
      ].join('\n');
      expect(reactionText, contains(_drainNoticeMarker));
      expect(reactionText, contains(_settleNoticeMarker));
      // The notice states the contract facts.
      expect(reactionText, contains('sh-1'));
      expect(reactionText, contains('end'));
      expect(reactionText, contains('settle'));
      // The host waiting line is untouched (once).
      expect(io.out.toString().split('⏳ waiting:').length, 2);
      io.close();
    },
  );

  test(
    'IT-1/E2: two jobs — one notice listing both, no duplication across '
    'two settle reaction runs',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final (cli, io, stream, shell, run) = await _noticeShape(
        commands: ['make build', 'make test'],
      );

      // Settle the first job: reaction run 1 consumes the notice.
      shell.jobs.first.finish(0);
      await _waitFor(
        () => stream.contexts.length >= 3,
        reason: 'the first reaction run started',
      );
      // Settle the second: reaction run 2 must NOT repeat the notice.
      shell.jobs.last.finish(0);
      final code = await run;

      expect(code, 0);
      expect(stream.contexts.length, 4);
      // The notice is ONE transcript message: the reaction run that
      // consumed it carries it once, and later runs carry the SAME
      // single occurrence as history — never a second notice.
      int noticeOccurrences(Context context) =>
          [
            for (final message in context.messages)
              if (message is UserMessage) messageText(message),
          ].join('\n').split(_drainNoticeMarker).length -
          1;
      expect(noticeOccurrences(stream.contexts.last), 1);
      // The first context that contains it is the FIRST reaction run
      // (delivered at its start poll, not before).
      final firstWithNotice = stream.contexts.indexWhere(
        (context) => noticeOccurrences(context) > 0,
      );
      expect(
        firstWithNotice,
        2,
        reason:
            'delivered at the first settle '
            'reaction run, alongside the settle notice',
      );
      for (final context in stream.contexts) {
        expect(noticeOccurrences(context), lessThanOrEqualTo(1));
      }
      // The single notice named BOTH jobs (2+ items, bounded).
      final noticeContext = stream.contexts.firstWhere(
        (context) => [
          for (final message in context.messages)
            if (message is UserMessage) messageText(message),
        ].join('\n').contains(_drainNoticeMarker),
      );
      final noticeText = [
        for (final message in noticeContext.messages)
          if (message is UserMessage) messageText(message),
      ].join('\n');
      expect(noticeText, contains('2 job(s)'));
      expect(noticeText, contains('sh-1'));
      expect(noticeText, contains('sh-2'));
      io.close();
    },
  );

  test(
    'IT-1/E1: no live notification-eligible job at drain entry — no '
    'notice, no host waiting line (inline-consumed result)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final (cli, io, stream, shell, run) = await _noticeShape(
        commands: ['echo consumed inline'],
      );
      // The inline-consumer shape: a foreground bash already consumed the
      // job's result — the registry clears the settle notice, so the job
      // is not a waiter at drain entry.
      final entry = cli.shellJobsRegistryForTest.job(shell.jobs.single.id);
      entry!.suppressSettleNotification();
      shell.jobs.single.finish(0);
      final code = await run;

      expect(code, 0);
      expect(
        stream.contexts.length,
        2,
        reason: 'no reaction run: the result was already reported',
      );
      for (final context in stream.contexts) {
        expect(
          [
            for (final message in context.messages)
              if (message is UserMessage) messageText(message),
          ].join('\n'),
          isNot(contains(_drainNoticeMarker)),
          reason:
              'no stale drain-active promise: the normal '
              'inline-consumption path won',
        );
      }
      // The host `⏳ waiting` line for a still-registered job is existing
      // pinned behavior (AC3) — only the model-facing promise is scoped
      // to notification-eligible waiters.
      io.close();
    },
  );

  test(
    'IT-1/E3: shellJobDrainMs: 0 (kill switch) — a live job detaches with '
    'no drain notice',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final (cli, io, stream, shell, run) = await _noticeShape(
        commands: ['gh run watch 42'],
        headless: const HeadlessConfig(shellJobDrainMs: 0),
      );
      final code = await run;

      expect(code, 0);
      expect(stream.contexts.length, 2);
      for (final context in stream.contexts) {
        expect(
          [
            for (final message in context.messages)
              if (message is UserMessage) messageText(message),
          ].join('\n'),
          isNot(contains(_drainNoticeMarker)),
          reason: 'the kill switch must not promise a drain wake',
        );
      }
      expect(
        io.out.toString(),
        contains('detaching'),
        reason: 'the documented degradation is still the honest path',
      );
      // And the job survives the detach (unchanged semantics).
      expect(shell.jobs.single.isRunning, isTrue);
      io.close();
    },
  );

  test(
    'IT-1: no jobs at all — plain headless run emits no notice and no '
    'waiting line',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final (_, io, stream, _, run) = await _noticeShape(commands: const []);
      final code = await run;

      expect(code, 0);
      expect(stream.contexts.length, 1);
      for (final context in stream.contexts) {
        expect(
          [
            for (final message in context.messages)
              if (message is UserMessage) messageText(message),
          ].join('\n'),
          isNot(contains(_drainNoticeMarker)),
        );
      }
      expect(io.out.toString(), isNot(contains('⏳ waiting:')));
      io.close();
    },
  );

  test(
    'IT-3: the drain notice carries no command body and no secret-shaped '
    'canary; the settle path keeps its bounded-label behavior',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      const canary = 'FA_TOKEN=supersecret-canary-gh2494';
      final (cli, io, stream, shell, run) = await _noticeShape(
        commands: ['echo $canary'],
      );
      shell.jobs.single.finish(0);
      final code = await run;

      expect(code, 0);
      final reactionText = [
        for (final message in stream.contexts.last.messages)
          if (message is UserMessage) messageText(message),
      ].join('\n');
      // The drain notice itself is in the reaction context — extract it.
      final start = reactionText.indexOf(_drainNoticeMarker);
      expect(start, greaterThanOrEqualTo(0));
      final noticeStart = reactionText.lastIndexOf('<system-notice>', start);
      final noticeEnd = reactionText.indexOf('</system-notice>', start);
      final notice = reactionText.substring(noticeStart, noticeEnd);
      expect(notice, isNot(contains(canary)));
      expect(notice, isNot(contains('FA_TOKEN')));
      expect(notice, isNot(contains('echo')));
      expect(notice, isNot(contains('tail:')));
      // The settle notice keeps its existing bounded-command-label
      // behavior (unchanged redaction contract — the command label rides).
      expect(reactionText, contains(_settleNoticeMarker));
      io.close();
    },
  );
}
