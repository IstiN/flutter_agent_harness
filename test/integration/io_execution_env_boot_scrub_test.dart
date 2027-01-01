/// Boot-env scrub at the real `IoExecutionEnv` shell boundary (gh-2891).
///
/// `IT-1`/`IT-2` prove that child shells spawned by [LocalShell] — the
/// single env builder behind foreground `exec` AND background
/// `startShellJob` — do not inherit the parent `fa` process's
/// `FA_LOG_FILE`, and that an explicit per-call `ShellExecOptions.env`
/// override still wins (AC4).
///
/// Two ambient variants per assertion:
///  - the `LocalShell.ambientEnvironmentOverride` seam (deterministic,
///    simulates a parent booted with `FA_LOG_FILE`);
///  - the REAL ambient path: when this test suite itself boots with
///    `FA_LOG_FILE` set (run `FA_LOG_FILE=/tmp/x.log dart test
///    test/integration/io_execution_env_boot_scrub_test.dart`), the child
///    must not see it either. The real-ambient tests self-skip when the
///    suite env does not carry the var.
@TestOn('vm')
@Tags(['integration'])
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

/// Whether the suite itself was booted with a parent `FA_LOG_FILE`.
final bool suiteHasRealAmbientLog = (Platform.environment['FA_LOG_FILE'] ?? '')
    .trim()
    .isNotEmpty;

/// (command, leaked) — the child-side probe: [command] prints/exits so
/// that `leaked(stdout, exitCode)` answers "did the child see the var?".
(String, bool Function(String stdout, int exitCode)) leakProbe() {
  if (Platform.isWindows) {
    return (
      // cmd expands to the value when defined, the literal when not.
      'echo %FA_LOG_FILE%',
      (stdout, _) => !stdout.trim().contains('%FA_LOG_FILE%'),
    );
  }
  return (
    'printenv FA_LOG_FILE',
    (stdout, exitCode) => exitCode == 0 && stdout.trim().isNotEmpty,
  );
}

/// The override probe: prints the value of `FA_LOG_FILE` as the child
/// sees it (both shells expand an explicitly exported var).
String overrideProbe() =>
    Platform.isWindows ? 'echo %FA_LOG_FILE%' : 'printenv FA_LOG_FILE';

void main() {
  late Directory tempDir;
  late LocalExecutionEnv env;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('boot-scrub-');
    env = LocalExecutionEnv(cwd: tempDir.path);
  });

  tearDown(() {
    LocalShell.ambientEnvironmentOverride = null;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('IT-1 foreground exec', () {
    test('seam: ambient FA_LOG_FILE does not reach the child', () async {
      const parentLog = '/parent/.dmtools/fa-trace.log';
      LocalShell.ambientEnvironmentOverride = {
        'FA_LOG_FILE': parentLog,
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
      };
      final (command, leaked) = leakProbe();

      final result = await env.exec(command);

      expect(result.getOrThrow().exitCode, anyOf(0, 1));
      expect(
        leaked(result.getOrThrow().stdout, result.getOrThrow().exitCode),
        isFalse,
        reason: 'child shell must boot with FA_LOG_FILE removed (gh-2891 AC1)',
      );
    });

    test(
      'real ambient: suite-booted FA_LOG_FILE does not reach the child',
      () async {
        final (command, leaked) = leakProbe();

        final result = await env.exec(command);

        expect(
          leaked(result.getOrThrow().stdout, result.getOrThrow().exitCode),
          isFalse,
          reason: 'real Platform.environment leak path (gh-2891 AC1)',
        );
      },
      skip: suiteHasRealAmbientLog
          ? null
          : 'boot the SUITE with FA_LOG_FILE=/tmp/x.log to exercise this',
    );

    test('AC4: explicit per-call env override still wins', () async {
      const childLog = '/tmp/explicit-child.log';

      final result = await env.exec(
        overrideProbe(),
        options: ShellExecOptions(env: {'FA_LOG_FILE': childLog}),
      );

      expect(result.getOrThrow().stdout.trim(), childLog);
    });

    test('non-boot FA_ vars are untouched (correlation preserved)', () async {
      LocalShell.ambientEnvironmentOverride = null;

      final result = await env.exec(
        'printenv FA_BIN',
        options: ShellExecOptions(env: {'FA_BIN': '/usr/local/bin/fa'}),
      );

      expect(result.getOrThrow().stdout.trim(), '/usr/local/bin/fa');
    });
  });

  group('IT-2 background job', () {
    test('seam: ambient FA_LOG_FILE does not reach a detached job', () async {
      const parentLog = '/parent/.dmtools/fa-trace.log';
      LocalShell.ambientEnvironmentOverride = {
        'FA_LOG_FILE': parentLog,
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
      };
      final (command, leaked) = leakProbe();
      final logPath = '${tempDir.path}/job-1.log';

      final job = await env.startShellJob(
        command,
        id: 'boot-scrub-job',
        logPath: logPath,
      );
      await job.getOrThrow().settled;
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final log = File(logPath).readAsStringSync();
      expect(
        leaked(log, 0),
        isFalse,
        reason:
            '60s auto-backgrounded jobs spawn via startShellJob (gh-2891 AC2/E2)',
      );
    });

    test('AC4: a job with an explicit per-call override still wins', () async {
      const childLog = '/tmp/explicit-job-child.log';
      final logPath = '${tempDir.path}/job-2.log';

      final job = await env.startShellJob(
        overrideProbe(),
        id: 'boot-scrub-override',
        logPath: logPath,
        options: ShellExecOptions(env: {'FA_LOG_FILE': childLog}),
      );
      await job.getOrThrow().settled;
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(File(logPath).readAsStringSync().trim(), childLog);
    });
  });
}
