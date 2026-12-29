part of 'memory_shell.dart';

extension _MemoryShellInterpreters on MemoryShell {
  // ---------------------------------------------------------------------------
  // sqlite3 (sql.js in the browser)
  // ---------------------------------------------------------------------------
  Future<_StageResult> _runSqlite(_Context ctx) async => _fromInterpreter(
    await runSqliteCommand(_fs, ctx.cwd, ctx.args, ctx.stdin),
  );

  /// Wraps a module interpreter result into pipeline bytes.
  _StageResult _fromInterpreter(InterpreterOutcome r) => _StageResult(
    stdout: utf8.encode(r.stdout),
    stderr: utf8.encode(r.stderr),
    exitCode: r.exitCode,
  );

  Future<_StageResult> _runPython(_Context ctx) async => _fromInterpreter(
    await runPythonCommand(_fs, ctx.cwd, ctx.args, stdin: ctx.stdin),
  );

  /// pip-lite for the web sandbox: installs pure-Python wheels through
  /// pyodide's micropip (loaded from the CDN on first real use; usage errors
  /// short-circuit before any network). See `sandbox_pip.dart`.
  Future<_StageResult> _runPip(_Context ctx) async {
    final r = await WebInterpreters.runPip(ctx.args);
    if (!r.available) return _interpreterUnavailable('pip');
    return _StageResult(
      stdout: utf8.encode(r.stdout),
      stderr: utf8.encode(r.stderr),
      exitCode: r.exitCode,
    );
  }

  Future<_StageResult> _runQjs(_Context ctx) async =>
      _fromInterpreter(await runQjsCommand(_fs, ctx.cwd, ctx.args));

  _StageResult _interpreterUnavailable(String name) {
    return _StageResult(
      stdout: const [],
      stderr: utf8.encode('$name: command not found\n'),
      exitCode: 127,
    );
  }

  /// ssh/scp/sftp exist in the web command set (so `which` reports them and
  /// the agent can react) but raw TCP is impossible in a browser, so every
  /// invocation fails with exit code 127.
  _StageResult _sshUnavailable(String name) {
    return _StageResult(
      stdout: const [],
      stderr: utf8.encode(
        '$name: not available in the web sandbox '
        '(browsers cannot open raw TCP connections)\n',
      ),
      exitCode: 127,
    );
  }
}
