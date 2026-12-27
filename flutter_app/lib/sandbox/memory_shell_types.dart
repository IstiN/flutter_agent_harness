part of 'memory_shell.dart';

/// `tr` argv operands (see `MemoryShell._tr`): the delete flag plus
/// SET1/SET2.
final class _TrArgsState {
  var delete = false;
  String? set1;
  String? set2;
}

/// Head/tail argv parse state (see `MemoryShell._headTail`): the line
/// count and operand paths.
final class _HeadTailArgsState {
  var count = 10;
  var bytes = false;
  final paths = <String>[];
}

/// Per-stage execution context passed to command implementations.
final class _Context {
  const _Context({
    required this.args,
    required this.options,
    required this.stdin,
    required this.cwd,
  });

  final List<String> args;
  final ShellExecOptions? options;
  final String? stdin;
  final String cwd;
}

/// Raw result of a single pipeline stage.
final class _StageResult {
  const _StageResult({
    required this.stdout,
    required this.stderr,
    required this.exitCode,
  });

  final List<int> stdout;
  final List<int> stderr;
  final int exitCode;
}

/// Wires the `test`/`[` evaluator to the in-memory filesystem.
final class _MemoryTestFs implements TestFs {
  const _MemoryTestFs(this._fs, this._cwd);

  final MemoryFileSystem _fs;
  final String _cwd;

  @override
  Future<bool> exists(String path) async =>
      (await _fs.exists(resolveSandboxPath(path, _cwd))).valueOrNull ?? false;

  @override
  Future<FileInfo?> fileInfo(String path) async =>
      (await _fs.fileInfo(resolveSandboxPath(path, _cwd))).valueOrNull;
}
