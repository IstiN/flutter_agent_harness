// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2494: the end-turn waiting contract for background shell jobs.
//
// Every model-facing bash background/handback and `bash_job` guidance
// surface must teach the settle wake instead of repeated polling: when
// only the job remains, do other work or END THE TURN — the completion
// notice wakes the agent. One-off inspection (bash_job status/output)
// and stop stay documented; sleep/status metronome advice is retired.
//
// UT-1 layer (pure text builders/schema). REG-1 additions at the bottom:
// the tool-token budget guard and the docs evidence guard.

import 'dart:async';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// A shell whose detached jobs register and stay running until the test
/// finishes them — the controllable background job (the drain-test
/// pattern, minimal for text assertions).
final class _JobShell implements Shell, BackgroundShell {
  final jobs = <_TextJob>[];

  @override
  bool get backgroundJobsSupported => true;

  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) async => const Ok(ShellExecResult(stdout: '', stderr: '', exitCode: 0));

  @override
  Future<Result<ShellJob, ExecutionError>> startShellJob(
    String command, {
    required String id,
    required String logPath,
    ShellExecOptions? options,
  }) async {
    final job = _TextJob(id: id, command: command, logPath: logPath);
    jobs.add(job);
    return Ok(job);
  }
}

final class _TextJob implements ShellJob {
  _TextJob({required this.id, required this.command, required this.logPath});

  @override
  final String id;
  @override
  final String command;
  @override
  final String logPath;
  @override
  int? get pid => null;
  @override
  int? get exitCode => null;
  @override
  bool get isRunning => true;
  @override
  String? get stopReason => null;
  @override
  Future<void> get settled => Completer<void>().future;
  @override
  Stream<String> get output => const Stream.empty();
  @override
  bool writeStdin(String data) => false;
  @override
  Future<void> stop() async {}
}

Future<void> main() async {
  final env = MemoryExecutionEnv(cwd: '/work', shell: _JobShell());
  final registry = ShellJobRegistry(env: env);
  final tool = shellTool(env, jobs: registry);
  final jobTool = bashJobTool(registry);

  group('bash end-turn guidance (gh-2494 UT-1)', () {
    test('shell tool description: end-turn contract in, poll advice out', () {
      final description = tool.description;
      // The retired wording must be gone from the description.
      expect(description, isNot(contains('check progress')));
      expect(description, isNot(contains('poll progress')));
      expect(description, isNot(contains('poll `bash_job`')));
      // The end-turn contract: background work means do other work or end
      // the turn; the notice wakes the agent.
      expect(description, contains('end your turn'));
      expect(description, contains('notice'));
      // Inspection/stop stay documented (E5/E6: purposeful use, honest
      // degradation for hosts without jobs).
      expect(description, contains('bash_job'));
    });

    test('shell tool description: token budget never grows (AC6)', () {
      // The description is priced into every request estimate at
      // 4 chars/token; the 27-tool 8192-token wiring fixture had ~13
      // tokens of headroom on main. The rewording replaces in place and
      // stays inside that documented budget: 859 = the pre-gh-2494
      // length with the jobs capability and the adoption sentence, +52 =
      // the ~13-token headroom the gh-1835 note documents.
      expect(tool.description.length, lessThanOrEqualTo(911));
    });

    test(
      'background: true result: end-turn contract in, poll advice out',
      () async {
        final result = await tool.execute(
          {
            'command': 'dart test --exclude-tags integration',
            'background': true,
          },
          null,
          null,
        );
        final text = result.content
            .whereType<TextContent>()
            .map((block) => block.text)
            .join('\n');
        expect(text, contains('Started background job '));
        expect(text, contains('Log: '));
        // The retired poll pointer is gone.
        expect(text, isNot(contains('check progress')));
        expect(text, isNot(contains('poll progress')));
        // End the turn when only the job remains; the notice wakes.
        expect(text, contains('end your turn'));
        expect(text, contains('notified'));
        // One-off inspection and stop remain documented.
        expect(text, contains('bash_job'));
        expect(text, contains('status'));
        expect(text, contains('output'));
        expect(text, contains('stop'));
      },
    );

    test(
      'bare long foreground sleep denial: settle wake, never wait advice',
      () async {
        final result = await tool.execute({'command': 'sleep 600'}, null, null);
        final text = result.content
            .whereType<TextContent>()
            .map((block) => block.text)
            .join('\n');
        expect(text, contains('Denied'));
        expect(text, contains('background: true'));
        // The wake contract, not a wait/poll instruction.
        expect(text, contains('wakes you'));
        expect(text, contains('end your turn'));
        expect(text, isNot(contains('collect progress')));
        // Foreground polling stays forbidden verbatim; the fix is the
        // background job plus the settle wake.
        expect(text, contains('Never poll in the foreground'));
      },
    );

    test(
      'auto-background handback: end-turn default, purposeful inspection',
      () {
        final text = autoBackgroundHandbackText(
          jobId: 'sh-9-abc',
          logPath: '/work/.fah/bash_jobs/sh-9-abc.log',
          elapsed: const Duration(seconds: 60),
        );
        // Anchored on the hand-back sentence the loop recognizes.
        expect(text, startsWith(stuckBackgroundHandbackSentence));
        // The retired poll branch is gone.
        expect(text, isNot(contains('poll progress')));
        // End the turn when only the job remains; the settle wakes.
        expect(text, contains('end your turn'));
        expect(text, contains('you will be notified'));
        // Stop+retry and one-off inspection stay documented.
        expect(text, contains('action: stop'));
        expect(text, contains('action: output'));
      },
    );

    test(
      'stuck-supervisor handback: end-turn contract in, poll advice out',
      () {
        final text = stuckBackgroundHandbackText(
          jobId: 'sh-3-xyz',
          logPath: '/work/.fah/bash_jobs/sh-3-xyz.log',
          supervisorMoved: true,
        );
        expect(text, startsWith(stuckBackgroundHandbackSentence));
        expect(text, isNot(contains('check progress')));
        expect(text, isNot(contains('poll progress')));
        expect(text, contains('end your turn'));
        expect(text, contains('You will be notified'));
      },
    );

    test('bash_job description: wait contract + purposeful inspection', () {
      final description = jobTool.description;
      // The end-turn contract: waiting is not a reason to keep polling.
      expect(description, contains('end your turn'));
      expect(description, contains('settle'), reason: 'the wake path is named');
      // Purposeful inspection vs the sleep/status metronome (E5).
      expect(description, contains('inspect'));
      expect(description, isNot(contains('poll progress')));
      // All three actions stay documented.
      expect(description, contains('"status"'));
      expect(description, contains('"output"'));
      expect(description, contains('"stop"'));
    });
  });

  /// REG-1 static guard: the retired poll wording is gone from every
  /// model-facing builder source, and the three docs carry the end-turn
  /// pattern plus the failure/recurrence evidence (AC4).
  group('gh-2494 REG-1 static guard', () {
    const retiredInLib = ['poll progress', 'check progress with bash_job'];
    for (final source in [
      'lib/src/tools/builtin_tools_bash.dart',
      'lib/src/tools/bash_auto_background.dart',
      'lib/src/tools/shell_jobs.dart',
      'lib/src/agent/stuck_tool.dart',
    ]) {
      test('no retired poll wording in $source', () {
        final text = File(source).readAsStringSync();
        for (final phrase in retiredInLib) {
          expect(text, isNot(contains(phrase)));
        }
      });
    }

    test('docs carry the end-turn pattern and the evidence numbers (AC4)', () {
      const evidence = ['81 minutes', '201', '499', '472'];
      for (final doc in [
        'docs/bench.md',
        'docs/agents/cli.md',
        'docs/agents/sdk-subsystems.md',
      ]) {
        final text = File(doc).readAsStringSync();
        expect(
          text.contains('end your turn') ||
              text.contains('ends its turn') ||
              text.contains('END-TURN') ||
              text.contains('end turn'),
          true,
          reason: '$doc names the end-turn wait pattern',
        );
        for (final number in evidence) {
          expect(
            text,
            contains(number),
            reason: '$doc carries the polling-failure evidence',
          );
        }
      }
    });
  });
}
