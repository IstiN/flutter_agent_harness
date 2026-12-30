@TestOn('vm')
library;

/// gh-2869 E2E-1: a REAL-timer headless drain. No fake `waitingClock`/
/// `waitingSleep` — the default `Future.delayed` seam runs against real
/// OS timers, with their natural kernel jitter (the exact condition that
/// spun the pre-fix loop through its 10-round cap at the first quiet
/// boundary, gh-2863 runs 52728062359 / 52739994085). A background job
/// sleeping ~900 ms under `shellJobQuietMs: 150` crosses ~6 real quiet
/// boundaries: the fixed drain consumes every crossing on cadence
/// (coherent early-wake arrival), steers the liveness notices, and
/// delivers the job's settle reaction turn with ZERO `detached` lines.

import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cli/headless_config.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

const _livenessMarker = ' elapsed · tail: ';

/// Routes every run by its call-time user texts: the settle notice
/// replays [settleScript], liveness notice runs answer 'noted.', the
/// lead runs replay [leadScripts].
class _RealTimerRouter {
  _RealTimerRouter({required List<List<AssistantMessageEvent>> leadScripts})
    : _leadScripts = List.of(leadScripts);

  final List<List<AssistantMessageEvent>> _leadScripts;
  final contexts = <Context>[];
  final lastUserTexts = <String>[];
  final continuations = <bool>[];

  String _lastUserText(Context context) {
    for (final message in context.messages.reversed) {
      if (message is UserMessage) return messageText(message);
    }
    return '';
  }

  bool _isToolContinuation(Context context) {
    for (final message in context.messages.reversed) {
      if (message is ToolResultMessage) return true;
      if (message is UserMessage) return false;
    }
    return false;
  }

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    contexts.add(context);
    final last = _lastUserText(context);
    final continuation = _isToolContinuation(context);
    lastUserTexts.add(last);
    continuations.add(continuation);
    final List<AssistantMessageEvent> script;
    if (!continuation && last.contains('finished with exit code')) {
      script = textTurn('suite finished green — response.md written');
    } else if (!continuation && last.contains(_livenessMarker)) {
      script = textTurn('still waiting.');
    } else if (_leadScripts.isNotEmpty) {
      script = _leadScripts.removeAt(0);
    } else {
      script = textTurn('noted.');
    }
    final stream = AssistantMessageEventStream();
    for (final event in script) {
      stream.push(event);
    }
    stream.end();
    return stream;
  }

  List<Context> get livenessRuns => [
    for (var i = 0; i < contexts.length; i++)
      if (!continuations[i] &&
          lastUserTexts[i].contains(_livenessMarker) &&
          !lastUserTexts[i].contains('finished with exit code'))
        contexts[i],
  ];
}

/// A [Shell] + [BackgroundShell] whose background jobs self-settle
/// successfully after [settleAfter] of REAL wall time (a real OS timer
/// wakes them) — the drain must ride real `Future.delayed` jitter.
class _RealTimerShell implements Shell, BackgroundShell {
  _RealTimerShell({this.settleAfter = const Duration(milliseconds: 900)});

  final Duration settleAfter;
  final jobs = <_RealTimerJob>[];

  @override
  bool get backgroundJobsSupported => true;

  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) async => const Err(
    ExecutionError(
      ExecutionErrorCode.shellUnavailable,
      'No shell is available in this environment',
    ),
  );

  @override
  Future<Result<ShellJob, ExecutionError>> startShellJob(
    String command, {
    required String id,
    required String logPath,
    ShellExecOptions? options,
  }) async {
    final job = _RealTimerJob(id: id, command: command, logPath: logPath);
    jobs.add(job);
    Timer(settleAfter, () => job.finish(0));
    return Ok(job);
  }
}

final class _RealTimerJob implements ShellJob {
  _RealTimerJob({
    required this.id,
    required this.command,
    required this.logPath,
  });

  @override
  final String id;
  @override
  final String command;
  @override
  final String logPath;
  @override
  int? get pid => null;

  int? _exitCode;
  final _settled = Completer<void>();

  @override
  bool get isRunning => !_settled.isCompleted;
  @override
  int? get exitCode => _exitCode;
  @override
  Future<void> get settled => _settled.future;
  @override
  String? get stopReason => null;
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

void main() {
  test(
    'gh-2869 E2E-1: real OS timers, ~900ms job at a 150ms quiet cadence — '
    'the job drains to completion, the settle turn runs, stdout carries '
    'zero detached lines',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      final io = FakeCliIO();
      final shell = _RealTimerShell();
      final stream = _RealTimerRouter(
        leadScripts: [
          toolTurn([
            const ToolCall(
              id: 't1',
              name: 'bash',
              arguments: {
                'command': 'dart test --exclude-tags integration',
                'background': true,
              },
            ),
          ]),
          textTurn('Started the suite in the background. Waiting on it.'),
        ],
      );
      final cli = AgentCli(
        config: AgentCliConfig(
          model: testModel,
          apiKey: '[REDACTED:Sensitive-Value]',
          env: MemoryExecutionEnv(cwd: '/work', shell: shell),
          sessionRoot: '/sessions',
          approvalMode: ApprovalMode.yolo,
          // ~6 real quiet crossings inside a generous ceiling: the drain
          // must consume each on cadence and finish on the settle.
          headless: const HeadlessConfig(
            shellJobDrainMs: 2500,
            shellJobQuietMs: 150,
          ),
        ),
        io: io,
        streamFunction: stream.call,
      );
      final code = await cli.runHeadless('run the full test suite');

      expect(code, 0);
      expect(shell.jobs.single.exitCode, 0);
      expect(
        io.out.toString(),
        isNot(contains('detached')),
        reason:
            'a healthy 900ms job must never detach — not on a round '
            'cap, not on the ceiling (AC1/E2E-1)',
      );
      expect(
        stream.livenessRuns.length,
        inInclusiveRange(1, 9),
        reason:
            '~6 real quiet crossings steered liveness notices — '
            'consumed coherently despite real timer jitter',
      );
      expect(
        io.out.toString(),
        contains('suite finished green'),
        reason:
            'the settle reaction turn delivered the job result '
            '(the gh-2507 exit compaction may be the newest call)',
      );
      expect(io.out.toString(), contains('suite finished green'));
      io.close();
    },
  );
}
