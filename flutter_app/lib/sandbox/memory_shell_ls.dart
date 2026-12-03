part of 'memory_shell.dart';

typedef BoolBoolListTriple = (bool, bool, List<String>);
typedef BoolBoolPair = (bool, bool);

extension _MemoryShellLs on MemoryShell {
  Future<_StageResult> _ls(_Context ctx) async {
    final (showAll, longMode, paths) = _parseLsArgs(ctx.args);
    if (paths.isEmpty) paths.add('.');

    final out = StringBuffer();
    final err = StringBuffer();
    var exitCode = 0;
    var first = true;
    for (final arg in paths) {
      final (headerPrinted, failed) = await _listLsPath(
        out: out,
        err: err,
        arg: arg,
        cwd: ctx.cwd,
        showHeader: paths.length > 1,
        showAll: showAll,
        longMode: longMode,
        isFirst: first,
      );
      if (headerPrinted) first = false;
      if (failed) exitCode = 1;
    }
    return _StageResult(
      stdout: utf8.encode(out.toString()),
      stderr: utf8.encode(err.toString()),
      exitCode: exitCode,
    );
  }

  /// Splits `ls` arguments: a dash-prefixed word (`-la`) sets the short
  /// flags (`a` → hidden entries, `l` → long form); a bare `-` is a path,
  /// not a flag. Everything else is a path operand.
  BoolBoolListTriple _parseLsArgs(List<String> args) {
    var showAll = false;
    var longMode = false;
    final paths = <String>[];
    for (final arg in args) {
      if (arg.startsWith('-') && arg != '-') {
        if (arg.contains('a')) showAll = true;
        if (arg.contains('l')) longMode = true;
      } else {
        paths.add(arg);
      }
    }
    return (showAll, longMode, paths);
  }

  /// Emits one `ls` path into [out]/[err]: missing paths and unreadable
  /// directories report the shell error (`failed`); files print one line;
  /// directories print a `name:` header (blank-line separated unless this
  /// is the first listing) then their entries, dotfiles hidden unless
  /// [showAll]. Returns `(headerPrinted, failed)`.
  Future<BoolBoolPair> _listLsPath({
    required StringBuffer out,
    required StringBuffer err,
    required String arg,
    required String cwd,
    required bool showHeader,
    required bool showAll,
    required bool longMode,
    required bool isFirst,
  }) async {
    final resolved = resolveSandboxPath(arg, cwd);
    final info = await _fs.fileInfo(resolved);
    if (info.isErr) {
      err.write('ls: cannot access $arg: No such file or directory\n');
      return (false, true);
    }
    final fileInfo = info.valueOrNull!;
    if (fileInfo.kind == FileKind.file) {
      out.writeln(_lsLine(fileInfo, longMode));
      return (false, false);
    }
    var headerPrinted = false;
    if (showHeader) {
      if (!isFirst) out.writeln();
      out.writeln('$arg:');
      headerPrinted = true;
    }
    final entries = await _fs.listDir(resolved);
    if (entries.isErr) {
      err.write('ls: cannot open directory $arg\n');
      return (headerPrinted, true);
    }
    _writeLsEntries(
      out,
      entries.valueOrNull!,
      showAll: showAll,
      longMode: longMode,
    );
    return (headerPrinted, false);
  }

  /// Writes the entries of one listed directory, dotfiles hidden unless
  /// [showAll].
  void _writeLsEntries(
    StringBuffer out,
    List<FileInfo> entries, {
    required bool showAll,
    required bool longMode,
  }) {
    for (final entry in entries) {
      if (!showAll && entry.name.startsWith('.')) continue;
      out.writeln(_lsLine(entry, longMode));
    }
  }

  /// One `ls` line: `ls -l` long form or the bare name.
  String _lsLine(FileInfo info, bool longMode) =>
      longMode ? _longLine(info) : info.name;

  String _longLine(FileInfo info) {
    final perms = info.kind == FileKind.directory ? 'drwxr-xr-x' : '-rw-r--r--';
    final size = info.size.toString().padLeft(8);
    return '$perms 1 fah fah $size Jan  1 00:00 ${info.name}';
  }
}
