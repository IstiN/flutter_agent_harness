part of 'memory_shell.dart';

extension _MemoryShellNetwork on MemoryShell {
  Future<_StageResult> _git(_Context ctx) async {
    final result = await _gitCommands.run(
      ctx.args,
      cwd: ctx.cwd,
      env: _effectiveEnv(ctx.options),
    );
    return _StageResult(
      stdout: utf8.encode(result.stdout),
      stderr: utf8.encode(result.stderr),
      exitCode: result.exitCode,
    );
  }

  Future<_StageResult> _toStage(Future<SandboxBuiltinResult> future) async {
    final r = await future;
    return _StageResult(
      stdout: r.stdout,
      stderr: r.stderr,
      exitCode: r.exitCode,
    );
  }

  Future<_StageResult> _curl(_Context ctx) {
    return _toStage(
      _builtinsFor(ctx).curl(
        ctx.args,
        stdinBytes: ctx.stdin == null ? null : utf8.encode(ctx.stdin!),
        timeout: ctx.options?.timeout,
        cancelToken: ctx.options?.cancelToken,
        cwd: ctx.cwd,
      ),
    );
  }

  Future<_StageResult> _wget(_Context ctx) {
    return _toStage(
      _builtinsFor(ctx).wget(
        ctx.args,
        timeout: ctx.options?.timeout,
        cancelToken: ctx.options?.cancelToken,
        cwd: ctx.cwd,
      ),
    );
  }

  Future<_StageResult> _jq(_Context ctx) {
    return _toStage(_builtinsFor(ctx).jq(ctx.args, stdin: ctx.stdin));
  }

  Future<_StageResult> _yq(_Context ctx) {
    return _toStage(_builtinsFor(ctx).yq(ctx.args, stdin: ctx.stdin));
  }

  Future<_StageResult> _diff(_Context ctx) {
    return _toStage(_builtinsFor(ctx).diff(ctx.args, stdin: ctx.stdin));
  }

  Future<_StageResult> _patch(_Context ctx) {
    return _toStage(_builtinsFor(ctx).patch(ctx.args, stdin: ctx.stdin));
  }

  Future<_StageResult> _nslookup(_Context ctx) {
    return _toStage(
      _builtinsFor(ctx).nslookup(ctx.args, timeout: ctx.options?.timeout),
    );
  }

  Future<_StageResult> _dig(_Context ctx) {
    return _toStage(
      _builtinsFor(ctx).dig(ctx.args, timeout: ctx.options?.timeout),
    );
  }

  Future<_StageResult> _whois(_Context ctx) {
    return _toStage(
      _builtinsFor(ctx).whois(ctx.args, timeout: ctx.options?.timeout),
    );
  }

  Future<_StageResult> _xz(_Context ctx, {required bool decompress}) =>
      _toStage(_builtinsFor(ctx).xz(ctx.args, decompress: decompress));

  Future<_StageResult> _bzip2(_Context ctx, {required bool decompress}) =>
      _toStage(_builtinsFor(ctx).bzip2(ctx.args, decompress: decompress));

  Future<_StageResult> _hashsum(String command, _Context ctx) =>
      _toStage(_builtinsFor(ctx).hashsum(command, ctx.args, stdin: ctx.stdin));
}
