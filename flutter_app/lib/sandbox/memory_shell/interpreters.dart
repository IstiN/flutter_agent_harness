// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import '../web_interpreters_stub.dart'
    if (dart.library.html) '../web_interpreters_web.dart';

import 'paths.dart';

typedef MessageExitCode = ({String message, int exitCode});
typedef ListMessageExitCodePair = (
  List<String>,
  ({String message, int exitCode})?,
);

/// A neutral command result: plain text the shell wraps into bytes.
typedef InterpreterOutcome = ({String stdout, String stderr, int exitCode});

/// The error/exit pair a utility driver turns into a `_StageResult`.
typedef CommandError = ({String message, int exitCode});

InterpreterOutcome _unavailable(String name) =>
    (stdout: '', stderr: '$name: command not found\n', exitCode: 127);

/// The parsed `sqlite3` command line (pure): `--version`, options, the
/// database path, and the SQL (joined positionals or stdin).
typedef SqliteArgs = ({
  bool wantVersion,
  String? dbPath,
  String sql,
  CommandError? error,
});

SqliteArgs parseSqliteArgs(List<String> args, {required String? stdin}) {
  if (_sqliteWantsVersion(args)) {
    return (wantVersion: true, dbPath: null, sql: '', error: null);
  }
  final (positionals, error) = _sqlitePositionals(args);
  if (error != null) {
    return (wantVersion: false, dbPath: null, sql: '', error: error);
  }
  final dbPath = positionals.isNotEmpty ? positionals[0] : null;
  final sql = _sqliteSql(positionals, stdin);
  return (wantVersion: false, dbPath: dbPath, sql: sql, error: null);
}

/// Whether the invocation asks for the sqlite3 version banner.
bool _sqliteWantsVersion(List<String> args) =>
    args.contains('--version') || args.contains('-version');

/// Whether [arg] is `-cmd` with its value operand available (accepted and
/// skipped, value and all).
bool _isSqliteCmdFlag(List<String> args, int i, String arg) =>
    arg == '-cmd' && i + 1 < args.length;

/// Whether [arg] is an accepted output-mode no-op flag.
bool _isSqliteModeFlag(String arg) =>
    arg == '-csv' || arg == '-list' || arg == '-readonly';

/// The unsupported-option error for a `-`-prefixed operand, or null.
MessageExitCode? _sqliteOptionError(String arg) {
  if (arg.startsWith('-') && arg != '-') {
    return (message: 'sqlite3: unsupported option $arg\n', exitCode: 1);
  }
  return null;
}

/// Walks [args] collecting positional operands, skipping the accepted
/// no-op flags (`-cmd value` consumes two slots); scanning stops at the
/// first unsupported option.
ListMessageExitCodePair _sqlitePositionals(List<String> args) {
  final positionals = <String>[];
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (_isSqliteCmdFlag(args, i, arg)) {
      // Accepted for parity with the WASM sqlite3; init commands are not
      // needed because the full SQL arrives as one argument or via stdin.
      i++;
    } else if (_isSqliteModeFlag(arg)) {
      // Output stays in the default `|`-separated list mode.
    } else {
      final error = _sqliteOptionError(arg);
      if (error != null) return (positionals, error);
      positionals.add(arg);
    }
  }
  return (positionals, null);
}

/// The SQL script: trailing operands joined, else the piped stdin.
String _sqliteSql(List<String> positionals, String? stdin) =>
    positionals.length > 1 ? positionals.sublist(1).join(' ') : (stdin ?? '');

/// Reads the database file the invocation names (`:memory:` names no file).
Future<Uint8List?> _readSqliteDb(
  FileSystem fs,
  String cwd,
  String? dbPath,
) async {
  if (dbPath == null || dbPath == ':memory:') return null;
  final read = await fs.readBinaryFile(resolveSandboxPath(dbPath, cwd));
  return read.isOk ? read.valueOrNull : null;
}

/// The `:memory:` database lives in sql.js only — there is no file to
/// read or persist.
bool _isMemorySqliteDb(String? dbPath) =>
    dbPath == null || dbPath == ':memory:';

/// Persists the exported database back after every invocation so it
/// survives across exec calls (sql.js keeps it in memory only).
Future<void> _writeBackSqliteDb(
  FileSystem fs,
  String cwd,
  String? dbPath,
  Uint8List? dbBytes,
) async {
  final path = _writableSqlitePath(dbPath);
  if (path == null || dbBytes == null) return;
  await fs.writeBinaryFile(resolveSandboxPath(path, cwd), dbBytes);
}

/// The on-disk target for a run's db bytes: null when the run persists no
/// db (null path) or the db lives in the shell's memory store.
String? _writableSqlitePath(String? dbPath) =>
    dbPath == null || _isMemorySqliteDb(dbPath) ? null : dbPath;

/// The stdout shape: sql.js output re-terminated with one newline.
String _sqliteStdout(String stdout) => stdout.isEmpty ? '' : '$stdout\n';

/// The stderr shape: a SQL error is surfaced as `Error: …`.
String _sqliteStderr(String stderr) => stderr.isEmpty ? '' : 'Error: $stderr\n';

/// Shapes a sql.js run: a non-empty stderr is a SQL error with exit 1.
InterpreterOutcome _sqliteOutcome(SqliteRunResult r) {
  final hasError = r.stderr.isNotEmpty;
  return (
    stdout: _sqliteStdout(r.stdout),
    stderr: _sqliteStderr(r.stderr),
    exitCode: hasError ? 1 : 0,
  );
}

/// Runs `sqlite3` against the in-memory filesystem: reads the database
/// file, executes via the browser-hosted sql.js, and serializes the
/// database back after every invocation so it persists across exec calls.
Future<InterpreterOutcome> runSqliteCommand(
  FileSystem fs,
  String cwd,
  List<String> args,
  String? stdin,
) async {
  final parsed = parseSqliteArgs(args, stdin: stdin);
  // `--version` wins over later option errors, exactly as the original
  // version check ran before the option loop.
  if (parsed.wantVersion) {
    final version = await WebInterpreters.sqliteVersion();
    return _versionBanner('sqlite3', version, '$version (Fa sandbox sql.js)\n');
  }
  final error = parsed.error;
  if (error != null) {
    return (stdout: '', stderr: error.message, exitCode: error.exitCode);
  }
  final dbBytes = await _readSqliteDb(fs, cwd, parsed.dbPath);
  final result = await WebInterpreters.runSqlite(parsed.sql, dbBytes);
  if (!result.available) return _unavailable('sqlite3');
  await _writeBackSqliteDb(fs, cwd, parsed.dbPath, result.dbBytes);
  return _sqliteOutcome(result);
}

/// The shared usage error of the snippet interpreters (exit 2).
InterpreterOutcome _usage(String usage) =>
    (stdout: '', stderr: usage, exitCode: 2);

/// Shapes a version probe: a `null` version means the browser engine is
/// absent; otherwise [banner] goes out on stdout.
InterpreterOutcome _versionBanner(
  String name,
  String? version,
  String banner,
) => version == null
    ? _unavailable(name)
    : (stdout: banner, stderr: '', exitCode: 0);

/// The trailing newline the shell emits on a non-empty output line (pure).
String _terminator(String s) => s.isEmpty ? '' : '$s\n';

/// Shapes a snippet run: unavailable → 127, a non-empty stderr → exit 1;
/// otherwise stdout/stderr each gain the terminal newline the shell emits.
/// Public for the interpreters tables (same util tier as
/// [interpreterCode]).
InterpreterOutcome snippetOutcome(String name, InterpreterResult r) {
  if (!r.available) return _unavailable(name);
  final hasError = r.stderr.isNotEmpty;
  return (
    stdout: _terminator(r.stdout),
    stderr: _terminator(r.stderr),
    exitCode: hasError ? 1 : 0,
  );
}

/// Runs `python`/`python3`: `--version`/`-V`, inline `-c`, or a script file.
Future<InterpreterOutcome> runPythonCommand(
  FileSystem fs,
  String cwd,
  List<String> args, {
  String? stdin,
}) async {
  if (_pythonVersionFlags.any(args.contains)) {
    return _pythonVersionOutcome();
  }
  var code = await interpreterCode(fs, cwd, args, flag: '-c');
  // `python3 <<'EOF'` and bare `python3` read the program from stdin.
  final fromStdin = _pythonReadsProgramFromStdin(code, args, stdin);
  if (fromStdin) code = stdin;
  final programStdin = fromStdin ? null : stdin;
  if (code == null) {
    return _usage(
      'usage: python3 [--version] [-c code] [script.py] [args...]\n',
    );
  }
  return snippetOutcome(
    'python3',
    await WebInterpreters.runPython(
      code,
      cwd: cwd,
      stdin: programStdin,
      fs: fs,
    ),
  );
}

const _pythonVersionFlags = ['--version', '-V'];

Future<InterpreterOutcome> _pythonVersionOutcome() async {
  final version = await WebInterpreters.pythonVersion();
  return _versionBanner('python3', version, 'Python $version\n');
}

bool _pythonReadsProgramFromStdin(
  String? code,
  List<String> args,
  String? stdin,
) => code == null && args.isEmpty && stdin != null && stdin.isNotEmpty;

/// Runs `qjs`/`js`: `--version`/`-v`, inline `-e`, or a script file.
Future<InterpreterOutcome> runQjsCommand(
  FileSystem fs,
  String cwd,
  List<String> args,
) async {
  if (args.contains('--version') || args.contains('-v')) {
    final version = await WebInterpreters.qjsVersion();
    return _versionBanner('qjs', version, '$version\n');
  }
  final code = await interpreterCode(fs, cwd, args, flag: '-e');
  if (code == null) {
    return _usage('usage: qjs [--version] [-e code] [script.js] [args...]\n');
  }
  return snippetOutcome('qjs', await WebInterpreters.runQjs(code));
}

/// Extracts the code to run: inline via [flag], or a script file's content.
Future<String?> interpreterCode(
  FileSystem fs,
  String cwd,
  List<String> args, {
  required String flag,
}) async {
  for (var i = 0; i < args.length; i++) {
    if (args[i] == flag) {
      if (i + 1 < args.length) return args[i + 1];
      return null;
    }
    if (args[i].startsWith('-')) continue;
    final resolved = resolveSandboxPath(args[i], cwd);
    final read = await fs.readTextFile(resolved);
    if (read.isErr) return null;
    return read.valueOrNull!;
  }
  return null;
}
