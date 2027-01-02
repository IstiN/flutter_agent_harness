@TestOn('vm')
library;

/// gh-3227 AC4 — the headless drain refreshes its deadline when a
/// settle/liveness reaction turn SPAWNS new background work.
///
/// The gh-3224 incident shape: unit shards settle mid-drain, the reaction
/// turn launches the next stage (a rerun / integration shards), and the
/// drain detached mid-shard because `awaitHeadlessBackgroundJobs()`
/// computes ONE fixed `deadline = waitingClock() + shellJobDrainMs` at
/// drain entry — the stage-2 job inherited only the LEFTOVER of the
/// previous job's window (`drain ceiling … reached — detaching` at
/// 08:39:00, leg dead without `outputs/response.md`).
///
/// Contracts pinned here:
///   AC4  a stage-2 job spawned by a settle reaction turn gets up to a
///        FULL `shellJobDrainMs` from the reaction turn's completion —
///        the drain must NOT detach while it still runs.
///   REG  a never-settling job under liveness reaction turns that spawn
///        NOTHING still detaches at the ORIGINAL `shellJobDrainMs`
///        ceiling (gh-1459/gh-2869: the passive runaway must not gain
///        budget from merely being talked about).

import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cli/headless_config.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

const _stage1Command = 'dart test shard 0';
const _stage2Command = 'dart test integration shards — stage 2 rerun';
const _stage2DoneText = 'stage 2 green — response.md written';

/// Routes by the last user text: the lead turn spawns stage 1; the
/// stage-1 settle notice spawns stage 2 (a tool round); the stage-2
/// settle notice delivers the wrap-up.
class _Stage2Router {
  _Stage2Router();

  final contexts = <Context>[];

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
    // Steered notices (the gh-2494 drain entry) land AFTER the run
    // prompt, so route on the WHOLE user-text history, settle notices
    // first (they persist in history once delivered).
    final userTexts = [
      for (final message in context.messages)
        if (message is UserMessage) messageText(message),
    ].join('\n');
    List<AssistantMessageEvent> script;
    if (_isToolContinuation(context)) {
      script = textTurn('ack.');
    } else if (userTexts.contains(_stage2Command)) {
      script = textTurn(_stage2DoneText);
    } else if (userTexts.contains(_stage1Command)) {
      // Stage 1 settled: launch the stage-2 job (the reaction turn whose
      // spawn the drain must honor with a fresh window).
      script = toolTurn([
        const ToolCall(
          id: 't2',
          name: 'bash',
          arguments: {'command': _stage2Command, 'background': true},
        ),
      ]);
    } else if (userTexts.contains('Background shell-job drain active:')) {
      // The gh-2494 drain-entry notice starts its own idle reaction run:
      // acknowledge it, spawn NOTHING.
      script = textTurn('understood — the run stays alive, ending is fine.');
    } else if (userTexts.contains(' elapsed · tail: ')) {
      // A liveness notice: talk, spawn NOTHING.
      script = textTurn('still waiting.');
    } else {
      // The lead run: start stage 1 in the background.
      script = toolTurn([
        const ToolCall(
          id: 't1',
          name: 'bash',
          arguments: {'command': _stage1Command, 'background': true},
        ),
      ]);
    }
    final stream = AssistantMessageEventStream();
    for (final event in script) {
      stream.push(event);
    }
    stream.end();
    return stream;
  }
}

/// A [Shell] + [BackgroundShell] whose jobs settle after per-command REAL
/// wall delays (real OS timers, matching the drain's real Future.delayed).
class _StagedShell implements Shell, BackgroundShell {
  _StagedShell({this.settleAfter = const {}});

  /// command → settle delay; a command absent from the map NEVER settles.
  final Map<String, Duration> settleAfter;

  final jobs = <ShellJob>[];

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
    final job = _StagedJob(id: id, command: command, logPath: logPath);
    jobs.add(job);
    final delay = settleAfter[command];
    if (delay != null) {
      Timer(delay, () => job.finish(0));
    }
    return Ok(job);
  }
}

final class _StagedJob implements ShellJob {
  _StagedJob({required this.id, required this.command, required this.logPath});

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

AgentCli _cli({
  required Shell shell,
  required _Stage2Router stream,
  required HeadlessConfig headless,
  required FakeCliIO io,
}) => AgentCli(
  config: AgentCliConfig(
    model: testModel,
    apiKey: 'test-key',
    env: MemoryExecutionEnv(cwd: '/work', shell: shell),
    sessionRoot: '/sessions',
    approvalMode: ApprovalMode.yolo,
    headless: headless,
  ),
  io: io,
  streamFunction: stream.call,
);

void main() {
  test(
    'AC4: a stage-2 job spawned by the settle reaction turn gets a fresh '
    'drainMs window — the run drains it instead of detaching mid-shard',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      final io = FakeCliIO();
      final shell = _StagedShell(
        settleAfter: const {
          _stage1Command: Duration(milliseconds: 200),
          _stage2Command: Duration(milliseconds: 250),
        },
      );
      final stream = _Stage2Router();
      final cli = _cli(
        shell: shell,
        stream: stream,
        io: io,
        // Stage 1 settles at ~200 ms; its reaction turn spawns stage 2 at
        // ~225 ms which settles at ~475 ms. The ORIGINAL deadline (400 ms)
        // cuts stage 2 mid-run — only a refreshed window (~625 ms) drains
        // it (this is the exact RED condition: the pre-fix code detaches).
        headless: const HeadlessConfig(
          shellJobDrainMs: 400,
          shellJobQuietMs: 600, // no liveness steers in this scenario
        ),
      );

      final code = await cli.runHeadless('run the sharded verification');

      expect(code, 0);
      expect(shell.jobs, hasLength(2), reason: 'both stages were spawned');
      expect(
        io.out.toString(),
        isNot(contains('detached')),
        reason:
            'the stage-2 job settled INSIDE a fresh drainMs window — the '
            'pre-fix fixed deadline detached mid-shard (gh-3224, run '
            '53269120352)',
      );
      expect(io.out.toString(), contains(_stage2DoneText));
      io.close();
    },
  );

  test(
    'REG (gh-1459/gh-2869): a never-settling job under liveness reaction '
    'turns that spawn NOTHING still detaches at the original ceiling',
    timeout: const Timeout(Duration(seconds: 60)),
    () async {
      final io = FakeCliIO();
      final shell = _StagedShell(); // no settle delays: never settles
      final stream = _Stage2Router();
      final sw = Stopwatch()..start();
      final cli = _cli(
        shell: shell,
        stream: stream,
        io: io,
        headless: const HeadlessConfig(
          shellJobDrainMs: 500,
          shellJobQuietMs: 100,
        ),
      );

      final code = await cli.runHeadless('run the suite');

      sw.stop();
      expect(code, 0);
      expect(shell.jobs, hasLength(1));
      expect(
        io.out.toString(),
        contains('detached'),
        reason: 'the passive runaway must still hit the ceiling on schedule',
      );
      expect(
        sw.elapsed,
        lessThan(const Duration(seconds: 3)),
        reason:
            'liveness reaction turns spawned no new work — no deadline '
            'refresh, detach lands at the ORIGINAL shellJobDrainMs',
      );
      io.close();
    },
  );
}
