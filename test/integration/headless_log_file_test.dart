/// Headless `--log-file` flag proof (issue #91):
///
/// Boots the real CLI as a subprocess against the mock LLM and asserts the
/// live session trace lands in the tee file:
///
/// - the assistant reply is teed (`write` channel)
/// - tool-trace diagnostics are teed (`writeln` channel — stderr headless,
///   invisible in a stdout-only parent capture; exactly the issue's scenario)
/// - without the flag no file is written and stdout still carries the reply
@TestOn('vm')
@Tags(['integration'])
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'package:fa_llm_mock/fa_llm_mock.dart';

import 'fa_cube_headless_helper.dart';
import 'pty_harness.dart';

void main() {
  late Directory tempHome;
  late Directory workspace;

  setUp(() {
    tempHome = Directory.systemTemp.createTempSync('headless_log_home_');
    File('${tempHome.path}/.fah/config.yaml')
      ..createSync(recursive: true)
      ..writeAsStringSync('approvalMode: yolo\n');
    workspace = Directory.systemTemp.createTempSync('headless_log_ws_');
  });

  tearDown(() {
    tempHome.deleteSync(recursive: true);
    workspace.deleteSync(recursive: true);
  });

  /// Spawns one headless `fah` prompt (temp HOME, `--cwd <workspace>`),
  /// same convention as `fa_cube_headless_helper.dart`, with [extraArgs]
  /// appended before the prompt and [extraEnv] merged into the child env.
  Future<ProcessResult> runHeadless(
    MockLlmServer server,
    List<String> extraArgs, {
    Map<String, String> extraEnv = const {},
  }) {
    // gh-1300: honor the FA_BIN AOT seam (compiled ONCE per CI shard).
    final command = faCliCommand(
      [
        '--provider',
        'openai-completions',
        '--base-url',
        server.baseUrl,
        '--model',
        'mock-model',
        '--cwd',
        workspace.path,
        ...extraArgs,
        '-p',
        'hi',
      ],
      jitPrefix: const ['dart', 'run', 'bin/fah.dart'],
    );
    return Process.run(
      command.first,
      command.sublist(1),
      workingDirectory: Directory.current.path,
      environment: {
        // gh-760 review convention: the ambient dev/CI shell may export
        // FA_PROVIDERS_QUEUE (or real provider keys); the scrub keeps the
        // child on the mock instead of the developer's real queue.
        ...scrubbedChildEnv(),
        // Blank pins: Process.run merges the parent env by default,
        // so a key the scrub dropped would resurrect from the
        // developer shell; blanks read as unset at every consumer
        // (fa_cube_headless_helper convention).
        'FA_PROVIDER_TYPE': '',
        'FA_PROVIDER_NAME': '',
        'FA_PROVIDER_CONFIG': '',
        'FA_PROVIDER_CONFIG_BASE64': '',
        'FA_PROVIDERS_QUEUE': '',
        'FA_LOG_FILE': '',
        'OPENAI_API_KEY': 'mock',
        'HOME': tempHome.path,
        ...extraEnv,
      },
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    ).timeout(const Duration(minutes: 4));
  }

  test('--log-file tees the assistant reply and the tool trace', () async {
    final server = await MockLlmServer.start();
    addTearDown(server.stop);
    // Turn 1: the model calls `bash`; turn 2: the reply echoes the tool
    // result. The tool row trace line must reach the file even though
    // headless prints diagnostics to stderr (invisible in a stdout-only
    // parent capture — exactly the issue's scenario).
    server
      ..enqueueToolCall('bash', '{"command": "echo log-file-proof"}')
      ..enqueueToolResultEcho();

    final logPath = '${workspace.path}/trace.log';
    final result = await runHeadless(server, ['--log-file', logPath]);
    expect(result.exitCode, 0, reason: '${result.stderr}');

    final log = File(logPath).readAsStringSync();
    // The tool row grammar (issue #366) renders the bash COMMAND verbatim
    // (`echo …` included — only `cd … && …` collapses). gh-1931: ONE row
    // per call on the log surface — the end row (start row removed).
    expect(log, contains('✓ bash · echo log-file-proof'));
    expect(log, contains('log-file-proof'));
  });

  test(
    'without the flag the stdout trace is unchanged and no file lands',
    () async {
      final server = await MockLlmServer.start();
      addTearDown(server.stop);
      server.enqueueText('plain reply');

      final logPath = '${workspace.path}/absent.log';
      final result = await runHeadless(server, const []);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout as String, contains('plain reply'));
      expect(File(logPath).existsSync(), isFalse);
    },
  );

  test(
    'FA_LOG_FILE tees the trace when the flag is absent (issue #178)',
    () async {
      final server = await MockLlmServer.start();
      addTearDown(server.stop);
      server.enqueueText('env reply');

      final logPath = '${workspace.path}/env-trace.log';
      final result = await runHeadless(
        server,
        const [],
        extraEnv: {'FA_LOG_FILE': logPath},
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout as String, contains('env reply'));
      expect(File(logPath).readAsStringSync(), contains('env reply'));
    },
  );

  test('the --log-file flag wins over the FA_LOG_FILE env var', () async {
    final server = await MockLlmServer.start();
    addTearDown(server.stop);
    server.enqueueText('flag reply');

    final flagPath = '${workspace.path}/flag-trace.log';
    final envPath = '${workspace.path}/ignored-trace.log';
    final result = await runHeadless(
      server,
      ['--log-file', flagPath],
      extraEnv: {'FA_LOG_FILE': envPath},
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(File(flagPath).readAsStringSync(), contains('flag reply'));
    expect(File(envPath).existsSync(), isFalse);
  });

  /// The bash-tool command spawning one nested `fa -p` child: repo root as
  /// the shell cwd (the `dart run bin/fah.dart` package-config convention),
  /// the temp workspace re-attached via `--cwd`. No manual `FA_LOG_FILE`
  /// scrub in the command — the ambient inheritance IS the bug (gh-2891).
  String nestedFaCommand(MockLlmServer server, {String? inlineEnv}) {
    final repoRoot = Directory.current.path;
    final command = faCliCommand(
      [
        '--provider',
        'openai-completions',
        '--base-url',
        server.baseUrl,
        '--model',
        'mock-model',
        '--cwd',
        workspace.path,
        '-p',
        'nested child prompt gh2891',
      ],
      jitPrefix: ['dart', 'run', '$repoRoot/bin/fah.dart'],
    );
    final quoted = command.map((part) => '"$part"').join(' ');
    // POSIX: an inline assignment precedes the command; cmd: `set` + &&.
    return Platform.isWindows
        ? 'cd "$repoRoot" && ${inlineEnv == null ? '' : 'set "$inlineEnv" && '}'
              '$quoted'
        : "cd '$repoRoot' && ${inlineEnv == null ? '' : '$inlineEnv '}"
              '$quoted';
  }

  test(
    'E2E-1: a nested fa inside bash leaves the parent trace NUL-free',
    () async {
      final server = await MockLlmServer.start();
      addTearDown(server.stop);
      // Turn order is FIFO: (1) the parent's bash tool call, (2) the
      // child's own prompt while the bash tool blocks on it, (3) the
      // parent's echo reply over the child's stdout.
      server
        ..enqueueToolCall(
          'bash',
          jsonEncode({'command': nestedFaCommand(server)}),
        )
        ..enqueueText('nested child reply gh2891')
        ..enqueueToolResultEcho()
        // The host sleep-prevention watchdog (`systemd-inhibit … do sleep
        // 10`) can land its 10s iteration start inside this long bash
        // window; the survivor scan then adopts it and its settle notice
        // costs one extra turn. A spare scripted reply is consumed in that
        // case and left over otherwise — both orderings stay green.
        ..enqueueText('idle turn gh2891');

      final parentLog = '${workspace.path}/parent-trace.log';
      final result = await runHeadless(
        server,
        const [],
        extraEnv: {'FA_LOG_FILE': parentLog},
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');

      final bytes = File(parentLog).readAsBytesSync();
      // THE regression signature (gh-2891): a child fa inheriting
      // FA_LOG_FILE re-opens this file with O_TRUNC while the parent tee's
      // cursor stays at its old offset — the hole reads back as NUL bytes.
      expect(
        bytes.contains(0),
        isFalse,
        reason: 'parent trace must never contain a truncation hole',
      );
      final log = utf8.decode(bytes);
      // The parent's own boot header survives at offset 0, exactly once —
      // a child tee write would append a second note mid-file.
      expect(log, startsWith('note: --log-file "$parentLog"'));
      expect(
        'from the FA_LOG_FILE env var'.allMatches(log).length,
        1,
        reason: 'only the parent boot note may appear',
      );
      // The parent trace stays healthy: the tool row renders (the row
      // grammar collapses the `cd <repo> && …` prefix, issue #366) and the
      // echoed child stdout lands.
      expect(log, contains('✓ bash · '));
      expect(log, contains('nested child prompt gh2891'));
      expect(log, contains('nested child reply gh2891'));
      // The child booted with FA_LOG_FILE scrubbed away: it opened no tee
      // target at all — the only trace FILE at the workspace top level is
      // the parent's own (the bash job board logs live under .fah/).
      expect(
        Directory(
          workspace.path,
        ).listSync().map((e) => e.path).where((path) => path.endsWith('.log')),
        [parentLog],
      );
    },
  );

  test(
    'E2E-2: an inline FA_LOG_FILE override routes the child trace',
    () async {
      final server = await MockLlmServer.start();
      addTearDown(server.stop);
      final childLog = '${workspace.path}/child-trace.log';
      server
        ..enqueueToolCall(
          'bash',
          jsonEncode({
            'command': nestedFaCommand(
              server,
              inlineEnv: 'FA_LOG_FILE=$childLog',
            ),
          }),
        )
        ..enqueueText('inline child reply gh2891')
        ..enqueueToolResultEcho()
        // Spare for the watchdog adopt-turn (see E2E-1).
        ..enqueueText('idle turn gh2891');

      final parentLog = '${workspace.path}/parent-trace-2.log';
      final result = await runHeadless(
        server,
        const [],
        extraEnv: {'FA_LOG_FILE': parentLog},
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');

      // The explicit inline assignment wins (gh-2891 AC4): the child
      // tees its own trace into childLog…
      final childBytes = File(childLog).readAsBytesSync();
      expect(childBytes.contains(0), isFalse);
      final childLogText = utf8.decode(childBytes);
      expect(childLogText, contains('note: --log-file "$childLog"'));
      expect(childLogText, contains('inline child reply gh2891'));
      // …and the parent trace stays NUL-free with only its own note.
      final bytes = File(parentLog).readAsBytesSync();
      expect(bytes.contains(0), isFalse);
      final log = utf8.decode(bytes);
      expect(log, startsWith('note: --log-file "$parentLog"'));
      // Exactly one parent-named boot note: the child's own note (naming
      // childLog) echoes through the captured stdout, so the generic
      // suffix legitimately appears twice — only the parent-named line
      // must be single.
      expect('note: --log-file "$parentLog"'.allMatches(log).length, 1);
    },
  );
}
