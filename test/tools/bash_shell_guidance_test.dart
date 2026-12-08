// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2497: the bash tool's shell environment is explicit to the agent.
//
// 1. Runtime guidance (once, on the first successful result): names the
//    effective `sh` (dash / busybox ash / bash-POSIX) and teaches the
//    POSIX-only limits + the `bash -c '…'` escape. Never a static prompt
//    blob: unknown flavors add no line, the description stays unchanged.
// 2. Evidence-based failure hint: when a command FAILS with dash-only
//    syntax markers (`[: not found`, `Syntax error: "(" unexpected`,
//    `Bad substitution`), the failure text carries a hint to rerun
//    wrapped in `bash -c`. Exit-0 output merely mentioning a marker is
//    NOT a hint trigger (no false positives).

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// A shell that answers every exec with one canned result.
final class _ScriptedShell implements Shell {
  const _ScriptedShell(this.stdout, this.stderr, this.exitCode);

  final String stdout;
  final String stderr;
  final int exitCode;

  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) async =>
      Ok(ShellExecResult(stdout: stdout, stderr: stderr, exitCode: exitCode));
}

/// A shell whose detached jobs settle immediately with a canned exit code,
/// after writing the canned log text into the SHARED memory fs (the
/// yield-aware job path's `_settledInlineResult` reads it back). The fs
/// slot is set by the test after the env exists (the shell is the env's
/// constructor argument).
final class _SettlingJobShell implements Shell, BackgroundShell {
  _SettlingJobShell(this.logText, this.exitCode);

  MemoryExecutionEnv? fs;
  final String logText;
  final int exitCode;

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
    await fs!.writeFile(logPath, logText);
    return Ok(_SettlingJob(logPath, exitCode));
  }
}

final class _SettlingJob implements ShellJob {
  _SettlingJob(this.logPath, this.exitCode);

  @override
  final String logPath;

  @override
  final int exitCode;

  @override
  String get id => 'sh-fake';
  @override
  String get command => 'fake';

  @override
  int? get pid => null;

  @override
  bool get isRunning => false;

  @override
  String? get stopReason => null;

  @override
  Future<void> get settled => Future.value();

  @override
  Stream<String> get output => const Stream.empty();

  @override
  bool writeStdin(String data) => false;

  @override
  Future<void> stop() async {}
}

/// An in-memory env that reports a fixed [ShellFlavor]: a ForwardingFs
/// view over a canned-exec delegate plus the capability (the decorator
/// pattern the production wrappers use).
final class _FlavoredEnv extends ForwardingFs
    with ForwardingBackgroundShell
    implements ShellFlavorReporting {
  _FlavoredEnv({
    Shell shell = const _ScriptedShell('', '', 0),
    required this.flavor,
  }) : super(MemoryExecutionEnv(shell: shell));

  final ShellFlavor flavor;

  @override
  Future<ShellFlavor> shellFlavor() async => flavor;
}

String _text(ToolExecutionResult result) =>
    result.content.whereType<TextContent>().map((c) => c.text).join('\n');

/// Runs the bash tool call and returns the failure verdict text (the
/// thrown StateError's message) or, on success, the result text.
Future<String> _runText(AgentTool tool, Map<String, dynamic> args) async {
  try {
    return _text(await tool.execute(args, null, null));
  } on StateError catch (error) {
    return error.message;
  }
}

void main() {
  group('bashShellSyntaxHint (gh-2497 markers)', () {
    test('each dash-only marker triggers the hint', () {
      for (final output in const [
        'sh: 2: /tmp/fa/cmd.sh: [: not found',
        'sh: 2: Syntax error: "(" unexpected',
        'sh: 1: Bad substitution',
        'some output\nsh: 65: cmd.sh: [[: not found',
      ]) {
        final hint = bashShellSyntaxHint(output);
        expect(hint, isNotNull, reason: 'no hint for: $output');
        expect(hint, contains('bash -c'));
      }
    });

    test('plain failures and clean output produce no hint', () {
      expect(bashShellSyntaxHint(''), isNull);
      expect(
        bashShellSyntaxHint(
          "ls: cannot access '/nope': No such file or directory",
        ),
        isNull,
      );
      expect(bashShellSyntaxHint('error: expected 2 files, found 3'), isNull);
    });
  });

  group('bash tool exit-failure hint', () {
    test('a `[[` under dash fails with the bash -c hint', () async {
      final tool = shellTool(
        MemoryExecutionEnv(
          shell: const _ScriptedShell(
            '',
            'sh: 2: /tmp/fa_sh_cmd/cmd.sh: [[: not found\n',
            127,
          ),
        ),
      );
      final text = await _runText(tool, {'command': '[[ -n x ]] && echo ok'});
      expect(text, contains('Command exited with code 127'));
      expect(text, contains('bash -c'));
    });

    test('a process-substitution parse error carries the hint', () async {
      final tool = shellTool(
        MemoryExecutionEnv(
          shell: const _ScriptedShell(
            '',
            'sh: 2: Syntax error: "(" unexpected\n',
            2,
          ),
        ),
      );
      final text = await _runText(tool, {'command': 'diff <(a) <(b)'});
      expect(text, contains('Command exited with code 2'));
      expect(text, contains('bash -c'));
    });

    test('Bad substitution carries the hint', () async {
      final tool = shellTool(
        MemoryExecutionEnv(
          shell: const _ScriptedShell('', 'sh: 1: Bad substitution\n', 2),
        ),
      );
      final text = await _runText(tool, {'command': 'echo \${x,,}'});
      expect(text, contains('bash -c'));
    });

    test('the hint appears exactly once even with several markers', () async {
      final tool = shellTool(
        MemoryExecutionEnv(
          shell: const _ScriptedShell(
            '',
            'sh: 2: cmd.sh: [[: not found\nsh: 3: Bad substitution\n',
            127,
          ),
        ),
      );
      final text = await _runText(tool, {'command': 'mixed'});
      expect('bash -c'.allMatches(text), hasLength(1));
    });

    test('an ordinary failure gets no hint (evidence-based only)', () async {
      final tool = shellTool(
        MemoryExecutionEnv(
          shell: const _ScriptedShell(
            '',
            "ls: cannot access '/nope': No such file or directory\n",
            1,
          ),
        ),
      );
      final text = await _runText(tool, {'command': 'ls /nope'});
      expect(text, isNot(contains('bash -c')));
    });

    test('exit-0 output merely mentioning a marker gets no hint', () async {
      final tool = shellTool(
        MemoryExecutionEnv(
          shell: const _ScriptedShell(
            'grep found 1 occurrence of [[: not found in old logs',
            '',
            0,
          ),
        ),
      );
      final text = await _runText(tool, {'command': "grep 'not found' log"});
      expect(text, isNot(contains('bash -c')));
    });
  });

  group('bash tool job-path failure hint', () {
    Future<String> jobCallText(String logText, int exitCode) async {
      final shell = _SettlingJobShell(logText, exitCode);
      final env = MemoryExecutionEnv(cwd: '/work', shell: shell);
      shell.fs = env;
      final registry = ShellJobRegistry(env: env);
      final tool = shellTool(env, jobs: registry);
      // Default auto-background threshold + no timeout = the yield-aware
      // job path; the job settles immediately, so the call resolves with
      // the classic inline verdict.
      return _runText(tool, {'command': 'whatever'});
    }

    test('a settled job failing with a marker carries the hint', () async {
      final text = await jobCallText('sh: 2: cmd.sh: [[: not found\n', 127);
      expect(text, contains('Command exited with code 127'));
      expect(text, contains('bash -c'));
    });

    test('a settled job failing plainly gets no hint', () async {
      final text = await jobCallText('grep: no match\n', 1);
      expect(text, isNot(contains('bash -c')));
    });
  });

  group('shellFlavorGuidance (runtime, conditional)', () {
    test('dash and busybox teach the POSIX-only limits', () {
      final dash = shellFlavorGuidance(ShellFlavor.dash)!;
      expect(dash, contains('dash'));
      expect(dash, contains('bash -c'));
      expect(dash, contains('[[ ]'));
      final busybox = shellFlavorGuidance(ShellFlavor.busybox)!;
      expect(busybox, contains('busybox'));
      expect(busybox, contains('bash -c'));
    });

    test('bash-POSIX names the shell and the escape', () {
      final bash = shellFlavorGuidance(ShellFlavor.bash)!;
      expect(bash, contains('bash'));
      expect(bash, contains('bash -c'));
    });

    test('cmd teaches the Windows cmd.exe contract (gh-2691)', () {
      final cmd = shellFlavorGuidance(ShellFlavor.cmd)!;
      expect(cmd, contains('cmd.exe'));
      expect(cmd, contains('%VAR%'));
      expect(cmd, contains('cd'));
      expect(cmd, contains('powershell'));
    });

    test('unknown flavor teaches nothing', () {
      expect(shellFlavorGuidance(ShellFlavor.unknown), isNull);
    });
  });

  group('bash tool runtime guidance (once)', () {
    test('the first successful result carries the guidance, once', () async {
      final tool = shellTool(
        _FlavoredEnv(
          shell: const _ScriptedShell('ok', '', 0),
          flavor: ShellFlavor.dash,
        ),
      );
      final first = await _runText(tool, {'command': 'echo ok'});
      expect(first, contains('dash'));
      expect(first, contains('bash -c'));
      final second = await _runText(tool, {'command': 'echo ok again'});
      expect(second, isNot(contains('dash')));
    });

    test('the cmd guidance rides the first result, once (gh-2691)', () async {
      final tool = shellTool(
        _FlavoredEnv(
          shell: const _ScriptedShell('ok', '', 0),
          flavor: ShellFlavor.cmd,
        ),
      );
      final first = await _runText(tool, {'command': 'echo ok'});
      expect(first, contains('cmd.exe'));
      final second = await _runText(tool, {'command': 'echo ok again'});
      expect(second, isNot(contains('cmd.exe')));
    });

    test('an unknown flavor never adds guidance', () async {
      final tool = shellTool(
        _FlavoredEnv(
          shell: const _ScriptedShell('ok', '', 0),
          flavor: ShellFlavor.unknown,
        ),
      );
      final text = await _runText(tool, {'command': 'echo ok'});
      expect(text, 'ok');
    });

    test('an env without the capability never adds guidance', () async {
      final tool = shellTool(
        MemoryExecutionEnv(shell: const _ScriptedShell('ok', '', 0)),
      );
      final text = await _runText(tool, {'command': 'echo ok'});
      expect(text, 'ok');
    });

    test('the tool description stays free of shell guidance', () {
      final description = shellTool(
        _FlavoredEnv(
          shell: const _ScriptedShell('', '', 0),
          flavor: ShellFlavor.dash,
        ),
      ).description;
      expect(description, isNot(contains('dash')));
      expect(description, isNot(contains('bash -c')));
    });
  });

  // Owned CI regressions this feature shipped (gh-2497 rework): the
  // guidance line changed the bash tool's RESULT SHAPE and CHARTER.
  group('bash tool result contract (gh-2497 rework)', () {
    test(
      'the guidance rides the ONE text block — content stays single',
      () async {
        // Tool-result consumers (run-token isolation test, redaction hooks,
        // session persistence) read `result.content.single`. A second
        // content block throws `Bad state: Too many elements` there.
        final tool = shellTool(
          _FlavoredEnv(
            shell: const _ScriptedShell('ok', '', 0),
            flavor: ShellFlavor.dash,
          ),
        );
        final result = await tool.execute({'command': 'echo ok'}, null, null);
        expect(result.content, hasLength(1), reason: '${result.content}');
        final text = (result.content.single as TextContent).text;
        expect(text, contains('ok'));
        expect(text, contains('dash'));
      },
    );

    test('the guidance and hint texts are latin-1-safe', () {
      bool latin1Safe(String s) =>
          s.codeUnits.every((c) => c >= 0x20 && c < 0x7F);
      // fa_llm_mock's SSE writer answers `text/event-stream` without a
      // charset, so dart:io encodes the body latin-1 — an em dash or
      // ellipsis in the agent-visible text kills the response mid-write
      // and the CLI hangs to its spawn timeout.
      for (final flavor in ShellFlavor.values) {
        final guidance = shellFlavorGuidance(flavor);
        if (guidance == null) continue;
        expect(latin1Safe(guidance), isTrue, reason: guidance);
      }
      final hint = bashShellSyntaxHint('Bad substitution');
      expect(hint, isNotNull);
      expect(latin1Safe(hint!), isTrue, reason: hint);
    });
  });
}
