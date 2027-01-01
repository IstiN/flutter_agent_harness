import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// A [Shell] returning a canned result and recording its invocations.
class _FakeShell implements Shell {
  Result<ShellExecResult, ExecutionError> result = const Ok(
    ShellExecResult(stdout: 'out', stderr: '', exitCode: 0),
  );
  ShellExecOptions? lastOptions;

  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) async {
    lastOptions = options;
    return result;
  }
}

/// A [BackgroundShell] fake recording detached-job invocations.
class _FakeBackgroundShell extends _FakeShell
    implements Shell, BackgroundShell {
  ShellExecOptions? lastJobOptions;

  @override
  bool get backgroundJobsSupported => true;

  @override
  Future<Result<ShellJob, ExecutionError>> startShellJob(
    String command, {
    required String id,
    required String logPath,
    ShellExecOptions? options,
  }) async {
    lastJobOptions = options;
    return Ok(_FakeJob(id, command, logPath));
  }
}

class _FakeJob implements ShellJob {
  _FakeJob(this.id, this.command, this.logPath);

  @override
  final String id;
  @override
  final String command;
  @override
  final String logPath;

  @override
  int? get pid => null;
  @override
  bool get isRunning => false;
  @override
  int? get exitCode => 0;
  @override
  Future<void> get settled => Future.value();
  @override
  String? get stopReason => null;
  @override
  Stream<String> get output => const Stream.empty();
  @override
  bool writeStdin(String data) => false;
  @override
  Future<void> stop() async {}
}

void main() {
  group('BootEnvScrubExecutionEnv.exec', () {
    test('UT-1: strips the parent-echoed FA_LOG_FILE on exec', () async {
      final shell = _FakeShell();
      const parentLog = '/workspace/.dmtools/fa-trace.log';
      final env = BootEnvScrubExecutionEnv(
        MemoryExecutionEnv(cwd: '/work', shell: shell),
        parentBootEnv: {'FA_LOG_FILE': parentLog},
      );

      await env.exec(
        'printenv FA_LOG_FILE',
        options: ShellExecOptions(
          env: {'FA_LOG_FILE': parentLog, sessionIdEnvVar: 'sess-1'},
        ),
      );

      final seen = shell.lastOptions?.env;
      expect(
        seen?.containsKey('FA_LOG_FILE'),
        isFalse,
        reason: 'ambient echo removed (key gone, not blank)',
      );
      expect(seen?[sessionIdEnvVar], 'sess-1');
    });

    test('UT-3: an explicit override (different value) is preserved', () async {
      final shell = _FakeShell();
      final env = BootEnvScrubExecutionEnv(
        MemoryExecutionEnv(cwd: '/work', shell: shell),
        parentBootEnv: {'FA_LOG_FILE': '/parent/trace.log'},
      );

      await env.exec(
        'FA_LOG_FILE=/tmp/child.log fa -p hi',
        options: ShellExecOptions(env: {'FA_LOG_FILE': '/custom/child.log'}),
      );

      expect(shell.lastOptions?.env?['FA_LOG_FILE'], '/custom/child.log');
    });

    test('entries with no parent echo pass through untouched', () async {
      final shell = _FakeShell();
      final env = BootEnvScrubExecutionEnv(
        MemoryExecutionEnv(cwd: '/work', shell: shell),
      );

      await env.exec(
        'echo hi',
        options: ShellExecOptions(env: {'FA_LOG_FILE': '/only/here.log'}),
      );

      expect(shell.lastOptions?.env?['FA_LOG_FILE'], '/only/here.log');
    });

    test(
      'no boot vars anywhere: the options instance is forwarded as-is',
      () async {
        final shell = _FakeShell();
        final env = BootEnvScrubExecutionEnv(
          MemoryExecutionEnv(cwd: '/work', shell: shell),
          parentBootEnv: {'FA_LOG_FILE': '/parent/trace.log'},
        );
        final options = ShellExecOptions(env: {'A': '1'});

        await env.exec('echo hi', options: options);

        identical(shell.lastOptions, options);
      },
    );
  });

  group('BootEnvScrubExecutionEnv.startShellJob', () {
    test(
      'UT-2: strips the parent-echoed FA_LOG_FILE on background jobs',
      () async {
        final shell = _FakeBackgroundShell();
        const parentLog = '/workspace/.dmtools/fa-trace.log';
        final env = BootEnvScrubExecutionEnv(
          MemoryExecutionEnv(cwd: '/work', shell: shell),
          parentBootEnv: {'FA_LOG_FILE': parentLog},
        );

        final job = await env.startShellJob(
          'dart test',
          id: 'job-1',
          logPath: '/tmp/job-1.log',
          options: ShellExecOptions(env: {'FA_LOG_FILE': parentLog}),
        );

        expect(job.getOrThrow().id, 'job-1');
        expect(
          shell.lastJobOptions?.env?.containsKey('FA_LOG_FILE'),
          isFalse,
          reason: '60s auto-backgrounded jobs take this path (gh-2891 E2)',
        );
      },
    );
  });

  group('BootEnvScrubExecutionEnv composition', () {
    test(
      'UT-4: session vars + secrets survive, parent echo is scrubed',
      () async {
        final shell = _FakeShell();
        const parentLog = '/parent/trace.log';
        final leaf = BootEnvScrubExecutionEnv(
          MemoryExecutionEnv(cwd: '/work', shell: shell),
          parentBootEnv: {'FA_LOG_FILE': parentLog},
        );
        final env = SessionVarsExecutionEnv(
          SecretsExecutionEnv(leaf, {'MY_TOKEN': 'tkn-1'}),
          () => const {
            sessionIdEnvVar: 'sess-1',
            sessionFileEnvVar: '/work/s.jsonl',
            providerEnvVar: 'openai-completions',
            modelEnvVar: 'gpt-x',
          },
        );

        await env.exec('printenv FA_LOG_FILE');

        final seen = shell.lastOptions?.env;
        expect(seen?[sessionIdEnvVar], 'sess-1');
        expect(seen?[sessionFileEnvVar], '/work/s.jsonl');
        expect(seen?[providerEnvVar], 'openai-completions');
        expect(seen?[modelEnvVar], 'gpt-x');
        expect(seen?['MY_TOKEN'], 'tkn-1');
        expect(seen?.containsKey('FA_LOG_FILE'), isFalse);
        expect(seen?.containsKey(secretPresenceEnvVar), isTrue);
      },
    );

    test('caseInsensitive mode strips Windows casing variants', () async {
      final shell = _FakeShell();
      final env = BootEnvScrubExecutionEnv(
        MemoryExecutionEnv(cwd: '/work', shell: shell),
        parentBootEnv: {'FA_LOG_FILE': '/parent/trace.log'},
        caseInsensitive: true,
      );

      await env.exec(
        'printenv fa_log_file',
        options: ShellExecOptions(env: {'fa_log_file': '/parent/trace.log'}),
      );

      expect(shell.lastOptions?.env?.containsKey('fa_log_file'), isFalse);
    });

    test('provider tier is not scrubed by default (opt-in)', () async {
      final shell = _FakeShell();
      final env = BootEnvScrubExecutionEnv(
        MemoryExecutionEnv(cwd: '/work', shell: shell),
        parentBootEnv: {'FA_LOG_FILE': '/p.log', 'FA_PROVIDER_TYPE': 'x'},
      );

      await env.exec(
        'echo hi',
        options: ShellExecOptions(env: {'FA_PROVIDER_TYPE': 'x'}),
      );

      expect(shell.lastOptions?.env?['FA_PROVIDER_TYPE'], 'x');
    });

    test(
      'capability forwarding: background support follows the delegate',
      () async {
        final env = BootEnvScrubExecutionEnv(
          MemoryExecutionEnv(cwd: '/work', shell: _FakeBackgroundShell()),
        );
        expect(env.backgroundJobsSupported, isTrue);
        final plain = BootEnvScrubExecutionEnv(
          MemoryExecutionEnv(cwd: '/work'),
        );
        expect(plain.backgroundJobsSupported, isFalse);
      },
    );
  });
}
