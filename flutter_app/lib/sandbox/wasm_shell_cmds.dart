

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:path/path.dart' as p;

import 'package:fa/services/app_log.dart';
import 'package:fa/sandbox/sandbox_builtins.dart';
import 'package:fa/sandbox/shell_parser.dart';
import 'package:fa/sandbox/wasm_shell_builtins.dart';
import 'package:fa/sandbox/wasm_shell_ssh.dart';
import 'wasm_shell.dart';
import 'wasm_shell_paths.dart';
import 'wasm_shell_stages.dart';

/// Internal: shared across the wasm_shell facade files.
extension WasiShellCmds on WasiSandboxShell {
  // ---------------------------------------------------------------------------
  // Builtin command implementations
  // ---------------------------------------------------------------------------

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> testBuiltin(Stage stage) async {
    final rawArgs = stage.args.toList();
    final error = validateTestInvocation(stage.command, rawArgs);
    if (error != null) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('$error\n'),
          exitCode: 2,
        ),
      );
    }
    if (stage.command == '[') rawArgs.removeLast();
    try {
      final value = await TestEvaluator(
        fileExists: (path) async {
          try {
            return await io.File(
              hostFile(resolveSandboxPath(path, currentDir)).path,
            ).exists();
          } on Object {
            return false;
          }
        },
        dirExists: (path) async {
          try {
            return await io.Directory(
              hostFile(resolveSandboxPath(path, currentDir)).path,
            ).exists();
          } on Object {
            return false;
          }
        },
        fileSize: (path) async {
          try {
            return await io.File(
              hostFile(resolveSandboxPath(path, currentDir)).path,
            ).length();
          } on Object {
            return 0;
          }
        },
      ).evaluate(rawArgs);
      return Ok(
        StageResult(
          stdout: const [],
          stderr: const [],
          exitCode: value ? 0 : 1,
        ),
      );
    } on TestExpressionError catch (e) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('test: ${e.message}\n'),
          exitCode: 2,
        ),
      );
    } on FormatException catch (e) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('test: integer expected: $e\n'),
          exitCode: 2,
        ),
      );
    }
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> whichBuiltin(Stage stage) async {
    if (stage.args.isEmpty) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('which: missing argument\n'),
          exitCode: 1,
        ),
      );
    }
    final name = stage.args.first;
    if (isCommandAvailable(name)) {
      return Ok(
        StageResult(
          stdout: utf8.encode('/bin/$name\n'),
          stderr: const [],
          exitCode: 0,
        ),
      );
    }
    return Ok(
      StageResult(
        stdout: const [],
        stderr: utf8.encode('which: $name: not found\n'),
        exitCode: 1,
      ),
    );
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> commandBuiltin(
    Stage stage,
  ) async {
    if (stage.args.length >= 2 && stage.args[0] == '-v') {
      return Ok(await _commandNameResult(stage.args[1]));
    }
    return Ok(
      StageResult(
        stdout: const [],
        stderr: utf8.encode('command: unsupported usage\n'),
        exitCode: 1,
      ),
    );
  }

  /// The `command -v <name>` arm (gh-1848 split): `/bin/<name>` when the
  /// command is available, a `not found` line with exit 1 otherwise.
  Future<StageResult> _commandNameResult(String name) async {
    if (isCommandAvailable(name)) {
      return StageResult(
        stdout: utf8.encode('/bin/$name\n'),
        stderr: const [],
        exitCode: 0,
      );
    }
    return StageResult(
      stdout: const [],
      stderr: utf8.encode('command: $name: not found\n'),
      exitCode: 1,
    );
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> envBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final env = effectiveEnv(options);
    final (:assignments, :remaining) = splitEnvArgs(stage.args);

    if (remaining.isNotEmpty) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode(
            "env: '${remaining.first}': No such file or directory\n",
          ),
          exitCode: 127,
        ),
      );
    }

    final merged = <String, String>{...env, ...assignments};
    // gh-1444 AC4: rostered secret vars render as PRESENT/ABSENT lines —
    // presence is verifiable, values never render.
    return Ok(
      StageResult(
        stdout: utf8.encode(renderEnvListingWithSecretPresence(merged)),
        stderr: const [],
        exitCode: 0,
      ),
    );
  }

  /// Wires the shared [SandboxBuiltins] to the sandbox host filesystem,
  /// resolving paths against [cwd]. DNS and whois use the dart:io transports
  /// ([_systemDnsQuery], [_tcpWhois]).
  SandboxBuiltins _sandboxBuiltins(String cwd, {Duration? timeout}) {
    return SandboxBuiltins(
      httpClient: httpClient,
      dnsQuery: _systemDnsQuery,
      whoisConnector: (query, server) =>
          _tcpWhois(query, server, timeout: timeout),
      // gh-1444 AC3: curl/wget transport failures land in app.log with a
      // `[bridge]` line, not just in the tool result.
      logFailure: (line) => AppLog.i('bridge', line),
      readTextFile: (path) => readSandboxText(resolveSandboxPath(path, cwd)),
      writeBinaryFile: (path, bytes) =>
          _writeSandboxBytes(resolveSandboxPath(path, cwd), bytes),
      readBinaryFile: (path) =>
          readSandboxBytes(resolveSandboxPath(path, cwd)),
      listDirectory: (path) => _listSandboxDir(resolveSandboxPath(path, cwd)),
      removeFile: (path) => _removeSandboxFile(resolveSandboxPath(path, cwd)),
    );
  }

  /// Host read for the sandbox file at sandbox-absolute [path], `null` when
  /// it does not exist.
  Future<String?> readSandboxText(String path) async {
    final file = hostFile(path);
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  /// Host write for the sandbox file at sandbox-absolute [path].
  Future<void> _writeSandboxBytes(String path, List<int> bytes) async {
    final file = hostFile(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  /// Host binary read for the sandbox file at sandbox-absolute [path],
  /// `null` when it does not exist.
  Future<List<int>?> readSandboxBytes(String path) async {
    final file = hostFile(path);
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  /// Host listing of the sandbox directory at sandbox-absolute [path]:
  /// `null` when it is not a directory, empty when unreadable.
  Future<List<SandboxDirEntry>?> _listSandboxDir(String path) async {
    final host = hostPath(path);
    if (io.FileSystemEntity.typeSync(host) !=
        io.FileSystemEntityType.directory) {
      return null;
    }
    final entries = <SandboxDirEntry>[];
    try {
      await for (final entity in io.Directory(host).list(followLinks: false)) {
        entries.add((
          name: p.basename(entity.path),
          isDirectory: entity is io.Directory,
        ));
      }
    } on Object {
      // Unreadable directories list as empty.
    }
    return entries;
  }

  /// Host delete of the sandbox file at sandbox-absolute [path], no-op when
  /// it does not exist.
  Future<void> _removeSandboxFile(String path) async {
    final file = hostFile(path);
    if (await file.exists()) await file.delete();
  }

  /// Resolves DNS through the dart:io system resolver for A/AAAA/PTR (like
  /// native nslookup) and falls back to DNS-over-HTTPS for the record types
  /// `InternetAddress.lookup` cannot answer.
  Future<SandboxDnsResult> _systemDnsQuery(String name, String type) async {
    switch (type) {
      case 'A' || 'AAAA':
        return _systemLookupQuery(name, type);
      case 'PTR':
        return _systemPtrQuery(name);
      default:
        return SandboxBuiltins.dohQuery(httpClient, name, type);
    }
  }

  /// `A`/`AAAA` lookup through the system resolver: the answers keep only
  /// the requested address family.
  Future<SandboxDnsResult> _systemLookupQuery(String name, String type) async {
    final addresses = await io.InternetAddress.lookup(name);
    final wantV4 = type == 'A';
    return SandboxDnsResult(
      status: 0,
      resolver: 'system resolver',
      answers: [
        for (final address in addresses)
          if ((address.type == io.InternetAddressType.IPv4) == wantV4)
            SandboxDnsRecord(
              name: name,
              type: wantV4 ? 1 : 28,
              ttl: 0,
              data: address.address,
            ),
      ],
    );
  }

  /// `PTR` lookup through the system resolver; the query name must be a
  /// reverse-zone form (`4.3.2.1.in-addr.arpa`).
  Future<SandboxDnsResult> _systemPtrQuery(String name) async {
    final ip = SandboxBuiltins.ipv4FromPtrName(name);
    if (ip == null) {
      throw FormatException('unsupported PTR query name: $name');
    }
    final reversed = await io.InternetAddress(ip).reverse();
    return SandboxDnsResult(
      status: 0,
      resolver: 'system resolver',
      answers: [
        SandboxDnsRecord(name: name, type: 12, ttl: 0, data: reversed.host),
      ],
    );
  }

  /// Runs one raw whois exchange with [server] over TCP port 43.
  Future<String> _tcpWhois(
    String query,
    String server, {
    Duration? timeout,
  }) async {
    final socket = await io.Socket.connect(
      server,
      43,
      timeout: timeout ?? const Duration(seconds: 15),
    );
    try {
      socket.write('$query\r\n');
      await socket.flush();
      return await utf8.decoder.bind(socket).join();
    } finally {
      socket.destroy();
    }
  }

/// Internal: shared across the wasm_shell facade files.
  Ok<StageResult, ExecutionError> builtinOk(SandboxBuiltinResult result) {
    return Ok(
      StageResult(
        stdout: result.stdout,
        stderr: result.stderr,
        exitCode: result.exitCode,
      ),
    );
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> curlBuiltin(
    Stage stage,
    ShellExecOptions? options,
    String? inputSource,
  ) async {
    // Byte path: piped binaries (`cat img | curl -d @-`) must not go
    // through a UTF-8 decode (a FormatException there used to escape the
    // Result contract and abort the pipeline - issue #337 review).
    final stdinBytes = await _inputBytes(inputSource);
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
    ).curl(stage.args, stdinBytes: stdinBytes, timeout: options?.timeout);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> jqBuiltin(
    Stage stage,
    ShellExecOptions? options,
    String? inputSource,
  ) async {
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
    ).jq(stage.args, stdin: await stdinFromSource(stage, inputSource));
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> yqBuiltin(
    Stage stage,
    ShellExecOptions? options,
    String? inputSource,
  ) async {
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
    ).yq(stage.args, stdin: await stdinFromSource(stage, inputSource));
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> treeBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
    ).tree(stage.args);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> fileBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
    ).file(stage.args);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> xzBuiltin(
    Stage stage,
    ShellExecOptions? options, {
    required bool decompress,
  }) async {
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
    ).xz(stage.args, decompress: decompress);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> bzip2Builtin(
    Stage stage,
    ShellExecOptions? options, {
    required bool decompress,
  }) async {
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
    ).bzip2(stage.args, decompress: decompress);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> diffBuiltin(
    Stage stage,
    ShellExecOptions? options,
    String? inputSource,
  ) async {
    final builtins = _sandboxBuiltins(effectiveCwd(options));
    // Only a `-` operand reads the piped/redirected input; plain
    // `diff a b` ignores stdin like GNU diff.
    final stdin = stage.args.contains('-') && inputSource != null
        ? await builtins.readTextFile(inputSource)
        : null;
    final result = await builtins.diff(stage.args, stdin: stdin);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> patchBuiltin(
    Stage stage,
    ShellExecOptions? options,
    String? inputSource,
  ) async {
    final builtins = _sandboxBuiltins(effectiveCwd(options));
    final stdin = inputSource != null
        ? await builtins.readTextFile(inputSource)
        : null;
    final result = await builtins.patch(stage.args, stdin: stdin);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> nslookupBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
    ).nslookup(stage.args, timeout: options?.timeout);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> digBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
    ).dig(stage.args, timeout: options?.timeout);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> whoisBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
      timeout: options?.timeout,
    ).whois(stage.args, timeout: options?.timeout);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> sshBuiltin(
    Stage stage,
    ShellExecOptions? options,
    String? inputSource,
  ) async {
    final result = await WasmSshCommands(this)
        .builtinsFor(effectiveCwd(options))
        .ssh(
          stage.args,
          stdin: await _inputBytes(inputSource),
          env: effectiveEnv(options),
          timeout: options?.timeout,
        );
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> scpBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final result = await WasmSshCommands(this)
        .builtinsFor(effectiveCwd(options))
        .scp(
          stage.args,
          env: effectiveEnv(options),
          timeout: options?.timeout,
        );
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> sftpBuiltin(
    Stage stage,
    ShellExecOptions? options,
    String? inputSource,
  ) async {
    final cwd = effectiveCwd(options);
    final result = await WasmSshCommands(this)
        .builtinsFor(cwd)
        .sftp(
          stage.args,
          stdin: await _inputBytes(inputSource),
          env: effectiveEnv(options),
          cwd: cwd,
          timeout: options?.timeout,
        );
    return builtinOk(result);
  }

  /// Reads the piped/redirected input as raw bytes; [inputSource] is an
  /// absolute sandbox path (pipe temp file).
  Future<List<int>?> _inputBytes(String? inputSource) async {
    if (inputSource == null) return null;
    final file = hostFile(resolveSandboxPath(inputSource, currentDir));
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  /// Reads the piped/redirected input for jq/yq when no file argument is
  /// given; [inputSource] is an absolute sandbox path (pipe temp file).
  Future<String?> stdinFromSource(Stage stage, String? inputSource) async {
    // Builtins decide themselves whether a positional argument is an input
    // file (`jq FILTER file`) or something else (`curl -d @-`); the piped
    // stage input is always available to them.
    if (inputSource == null) return null;
    final file = hostFile(resolveSandboxPath(inputSource, currentDir));
    if (!await file.exists()) return null;
    return file.readAsString();
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> whoamiBuiltin() async {
    final user =
        io.Platform.environment['USER'] ??
        io.Platform.environment['USERNAME'] ??
        'Fa';
    return Ok(
      StageResult(
        stdout: utf8.encode('$user\n'),
        stderr: const [],
        exitCode: 0,
      ),
    );
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> cdBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final target = stage.args.isEmpty ? '/' : stage.args.first;
    final cwd = effectiveCwd(options);
    final resolved = resolveSandboxPath(target, cwd);
    try {
      final dir = io.Directory(hostPath(resolved));
      if (!dir.existsSync()) {
        return Ok(
          StageResult(
            stdout: const [],
            stderr: utf8.encode('cd: $target: No such file or directory\n'),
            exitCode: 1,
          ),
        );
      }
      currentDir = resolved;
      return Ok(const StageResult(stdout: [], stderr: [], exitCode: 0));
    } on Object catch (e) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('cd: $target: $e\n'),
          exitCode: 1,
        ),
      );
    }
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> pwdBuiltin(
    ShellExecOptions? options,
  ) async {
    final cwd = effectiveCwd(options);
    return Ok(
      StageResult(stdout: utf8.encode('$cwd\n'), stderr: const [], exitCode: 0),
    );
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> exportBuiltin(
    Stage stage,
  ) async {
    if (stage.args.isEmpty) {
      return Ok(
        StageResult(
          stdout: utf8.encode(formatExportListings(shellEnv)),
          stderr: const [],
          exitCode: 0,
        ),
      );
    }
    applyExportArgs(shellEnv, stage.args);
    return Ok(const StageResult(stdout: [], stderr: [], exitCode: 0));
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> wgetBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final result = await _sandboxBuiltins(
      effectiveCwd(options),
    ).wget(stage.args, timeout: options?.timeout);
    return builtinOk(result);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> duBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final parsed = parseDuArgs(stage.args);
    final cwd = effectiveCwd(options);
    final lines = <String>[];
    for (final path in parsed.paths) {
      final resolved = resolveSandboxPath(path, cwd);
      final host = hostPath(resolved);
      if (io.FileSystemEntity.typeSync(host) ==
          io.FileSystemEntityType.notFound) {
        return Ok(
          StageResult(
            stdout: const [],
            stderr: utf8.encode('du: $path: No such file or directory\n'),
            exitCode: 1,
          ),
        );
      }
      final bytes = await _duSize(host, recursive: !parsed.summarize);
      lines.add('${formatDuSize(bytes, human: parsed.human)}\t$resolved');
    }
    return Ok(
      StageResult(
        stdout: utf8.encode('${lines.join('\n')}\n'),
        stderr: const [],
        exitCode: 0,
      ),
    );
  }

  Future<int> _duSize(String hostPath, {required bool recursive}) async {
    final type = io.FileSystemEntity.typeSync(hostPath);
    if (type == io.FileSystemEntityType.file) {
      return io.File(hostPath).length();
    }
    if (type != io.FileSystemEntityType.directory) return 0;
    if (!recursive) {
      // Non-recursive du still counts the directory itself only.
      return 4096;
    }
    var total = 0;
    try {
      await for (final entity in io.Directory(
        hostPath,
      ).list(recursive: true, followLinks: false)) {
        if (entity is io.File) {
          try {
            total += await entity.length();
          } on Object {
            // Skip unreadable files.
          }
        }
      }
    } on Object {
      // Skip unreadable directories.
    }
    return total;
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> tacBuiltin(
    Stage stage,
    ShellExecOptions? options,
    String? inputSource,
  ) async {
    final cwd = effectiveCwd(options);
    final files = scanFlags(stage.args, const FlagSpec()).positional;
    if (files.isEmpty && inputSource != null) files.add(inputSource);
    if (files.isEmpty) {
      return Ok(const StageResult(stdout: [], stderr: [], exitCode: 0));
    }
    final out = StringBuffer();
    for (final file in files) {
      final hostFile = io.File(hostPath(resolveSandboxPath(file, cwd)));
      if (!hostFile.existsSync()) {
        return Ok(
          StageResult(
            stdout: const [],
            stderr: utf8.encode('tac: $file: No such file or directory\n'),
            exitCode: 1,
          ),
        );
      }
      out.write(reverseLines(await hostFile.readAsString()));
    }
    return Ok(
      StageResult(
        stdout: utf8.encode(out.toString()),
        stderr: const [],
        exitCode: 0,
      ),
    );
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> exprBuiltin(Stage stage) async {
    try {
      final value = _evalExpr(stage.args);
      // GNU expr: exit status is 1 when the result is 0 or the empty string.
      final exitCode = value == '0' || value.isEmpty ? 1 : 0;
      return Ok(
        StageResult(
          stdout: utf8.encode('$value\n'),
          stderr: const [],
          exitCode: exitCode,
        ),
      );
    } on FormatException catch (e) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('expr: ${e.message}\n'),
          exitCode: 2,
        ),
      );
    }
  }

  String _evalExpr(List<String> args) {
    if (args.isEmpty) throw const FormatException('missing operand');
    final stringFn = _evalStringFn(args);
    if (stringFn != null) return stringFn;
    return ExprEvaluator(args).evaluate();
  }

  /// String functions handled before integer parsing: `length`, `substr`.
  String? _evalStringFn(List<String> args) {
    if (args[0] == 'length') {
      if (args.length != 2) throw const FormatException('syntax error');
      return '${args[1].length}';
    }
    if (args[0] == 'substr') return _evalSubstr(args);
    return null;
  }

  /// POSIX `substr`: 1-based position and length, clamped to the string.
  String _evalSubstr(List<String> args) {
    if (args.length != 4) throw const FormatException('syntax error');
    final str = args[1];
    final pos = int.tryParse(args[2]);
    final len = int.tryParse(args[3]);
    if (pos == null || len == null) {
      throw const FormatException('non-numeric argument');
    }
    final start = (pos - 1).clamp(0, str.length);
    final end = (start + len).clamp(0, str.length);
    return str.substring(start, end);
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> idBuiltin(Stage stage) async {
    return Ok(
      StageResult(
        stdout: utf8.encode(idOutput(stage.args)),
        stderr: const [],
        exitCode: 0,
      ),
    );
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> unsetBuiltin(Stage stage) async {
    for (final arg in stage.args) {
      shellEnv.remove(arg);
    }
    return Ok(const StageResult(stdout: [], stderr: [], exitCode: 0));
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> relpathBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final paths = nonFlagArgs(stage.args);
    if (paths.isEmpty) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('relpath: missing operand\n'),
          exitCode: 1,
        ),
      );
    }
    final cwd = effectiveCwd(options);
    final from = resolveSandboxPath(paths[0], cwd);
    final start = paths.length > 1 ? resolveSandboxPath(paths[1], cwd) : cwd;
    final relative = sandboxRelativePath(from, start);
    return Ok(
      StageResult(
        stdout: utf8.encode('$relative\n'),
        stderr: const [],
        exitCode: 0,
      ),
    );
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> trBuiltin(
    Stage stage,
    String? inputSource,
  ) async {
    if (inputSource == null) {
      return Ok(const StageResult(stdout: [], stderr: [], exitCode: 0));
    }
    final file = hostFile(inputSource);
    if (!await file.exists()) {
      return Ok(const StageResult(stdout: [], stderr: [], exitCode: 0));
    }
    final invocation = parseTrArgs(stage.args);
    final error = validateTrInvocation(invocation);
    if (error != null) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('$error\n'),
          exitCode: 2,
        ),
      );
    }
    final output = applyTr(await file.readAsString(), invocation);
    return Ok(
      StageResult(stdout: utf8.encode(output), stderr: const [], exitCode: 0),
    );
  }

/// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> xargsBuiltin(
    Stage stage,
    ShellExecOptions? options,
    String? inputSource,
  ) async {
    if (inputSource == null) {
      return Ok(const StageResult(stdout: [], stderr: [], exitCode: 0));
    }
    final file = hostFile(inputSource);
    if (!await file.exists()) {
      return Ok(const StageResult(stdout: [], stderr: [], exitCode: 0));
    }
    final plan = parseXargsArgs(stage.args);
    if (plan.commandIndex >= stage.args.length) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('xargs: missing command\n'),
          exitCode: 1,
        ),
      );
    }
    final command = stage.args[plan.commandIndex];
    final initialArgs = stage.args.sublist(plan.commandIndex + 1);
    final invocations = xargsInvocations(
      initialArgs,
      await file.readAsLines(),
      plan.placeholder,
    );
    final stdout = <int>[];
    final stderr = <int>[];
    var exitCode = 0;
    for (final args in invocations) {
      final result = await runCommand(
        command: command,
        args: args,
        options: options,
        inputSource: null,
        captureStdout: true,
        captureStderr: true,
      );
      if (result.isErr) return result;
      final data = result.valueOrNull!;
      stdout.addAll(data.stdout);
      stderr.addAll(data.stderr);
      if (data.exitCode != 0) exitCode = data.exitCode;
    }
    return Ok(StageResult(stdout: stdout, stderr: stderr, exitCode: exitCode));
  }
}
