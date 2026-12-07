// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:wasm_run/wasm_run.dart';

import 'package:fa/services/app_log.dart';
import 'package:fa/sandbox/sandbox_builtins.dart';
import 'package:fa/sandbox/sandbox_host_paths.dart';
import 'package:fa/services/project_mount_env.dart';
import 'package:fa/sandbox/sandbox_pip.dart';
import 'package:fa/sandbox/sandbox_registry.dart';
import 'package:fa/sandbox/shell_job.dart';
import 'package:fa/sandbox/shell_parser.dart';
import 'package:fa/sandbox/shell_script.dart';
import 'package:fa/sandbox/python_http_bridge.dart';
import 'package:fa/sandbox/wasm_shell_builtins.dart';
import 'package:fa/sandbox/wasm_shell_git.dart';
import 'wasm_shell_cat.dart';
import 'wasm_shell_cmds.dart';
import 'wasm_shell_grep.dart';
import 'wasm_shell_paths.dart';
import 'wasm_shell_stage_io.dart';
import 'wasm_shell_stages.dart';
import 'wasm_shell_tier4.dart';
export 'wasm_shell_stages.dart' show StageResult;

typedef ModuleArgv = ({WasmModule? module, List<String> argv});

/// Normalized builtin handler of `_builtinRoutes` (#1713 route table).
typedef _BuiltinRoute =
    Future<Result<StageResult, ExecutionError>> Function(
      WasiSandboxShell,
      Stage,
      ShellExecOptions?,
      String?,
    );

/// A [Shell] backed by a sandbox of permissive WASI binaries.
///
/// This avoids the GPL licensing and portability problems of BusyBox by using
/// pre-built, MIT-licensed binaries:
///   - `coreutils.wasm` for the POSIX utility set
///   - `rg.wasm` for ripgrep
///   - `find.wasm` for uutils find
///   - `sed.wasm` for the uutils sed stream editor
///   - `awk.wasm` for goawk
///   - `tar.wasm` for tar archive creation/extraction
///   - `gzip.wasm` for gzip compression/decompression
///   - `zip.wasm` for zip archive creation/extraction
///   - `lua.wasm` for the Lua interpreter (gopher-lua, Lua 5.1)
///
/// `tree`, `file`, and `xz`/`bzip2` decompression (`unxz`/`bunzip2`) are
/// Dart builtins shared with the web shell (see `sandbox_builtins.dart`);
/// `base64` and the `md5sum`/`sha*sum` checksums are already served by the
/// `coreutils.wasm` applets, so they are not duplicated as builtins.
///
/// `pip`/`pip3` are pip-lite Dart builtins (see `sandbox_pip.dart`): they
/// install pure-Python wheels from PyPI into the python site-packages at
/// `/usr/local/lib/python3.14/site-packages`, which is exported to the
/// interpreter as `PYTHONPATH` on every python launch.
///
/// A tiny shell parser supports pipelines, `\u0026\u0026` / `||`, `;`, and
/// redirects. Each stage runs in its own WASM instance, so there is no need
/// for `fork`, `exec`, or process-level pipes — WASM does not expose those on
/// iOS/Android/Web.
final class WasiSandboxShell implements Shell, BackgroundShell, GitShellHost {
  /// Creates a shell backed by the provided WASM modules.
  ///
  /// The heavy interpreter modules ([python], [qjs], [sqlite3], [lua]) are
  /// optional (issue #640): `load()` leaves them null and passes a
  /// [moduleLoader], so a 29 MB `python.wasm` is compiled on the first
  /// `python` invocation instead of blocking app boot. Callers that compile
  /// everything up front (tests) may keep passing all four.
  WasiSandboxShell({
    required this.coreutils,
    required this.rg,
    required this.find,
    required this.sed,
    required this.awk,
    required this.tar,
    required this.gzip,
    required this.zip,
    this.python,
    this.qjs,
    this.sqlite3,
    this.lua,
    this.workingDirectory,
    this.sandboxHostPath,
    this.projectMount,
    http.Client? httpClient,
    this.moduleLoader,
    Map<String, WasmModule>? lazyModuleCache,
  }) : httpClient = httpClient ?? http.Client(),
       _lazyModules = lazyModuleCache ?? <String, WasmModule>{},
       currentDir = workingDirectory ?? '/' {
    _sweepStalePipeDirs();
  }

  /// `coreutils` multicall module.
  final WasmModule coreutils;

  /// Best-effort sweep of pipe dirs leaked by a previous crash (issue
  /// #1156 review): the `finally` cleanup cannot run when the app is
  /// killed mid-command, so dirs older than an hour are removed at shell
  /// construction — no live job can own them yet. Never throws.
  static const Duration _stalePipeDirAge = Duration(hours: 1);

  void _sweepStalePipeDirs() {
    final root = sandboxHostPath;
    if (root == null || root.isEmpty) return;
    try {
      final tmp = io.Directory('$root/.fah/tmp');
      if (!tmp.existsSync()) return;
      final cutoff = DateTime.now().subtract(_stalePipeDirAge);
      for (final entry in tmp.listSync()) {
        if (entry is! io.Directory) continue;
        if (!entry.uri.pathSegments.any((s) => s.startsWith('pipe-'))) {
          continue;
        }
        final modified = entry.statSync().modified;
        if (modified.isBefore(cutoff)) {
          entry.deleteSync(recursive: true);
        }
      }
    } on Object {
      // Sweep is opportunistic; a failure must never block the shell.
    }
  }

  /// ripgrep module.
  final WasmModule rg;

  /// find module.
  final WasmModule find;

  /// sed module.
  final WasmModule sed;

  /// awk module.
  final WasmModule awk;

  /// tar module.
  final WasmModule tar;

  /// gzip module.
  final WasmModule gzip;

  /// zip/unzip module.
  final WasmModule zip;

  /// CPython module (Python 3.14, WASI build). Null until the lazy
  /// loader compiles `python.wasm` on first use (issue #640).
  final WasmModule? python;

  /// QuickJS module (JavaScript engine, WASI build). Lazily compiled.
  final WasmModule? qjs;

  /// SQLite CLI module (WASI build from the official amalgamation).
  /// Lazily compiled.
  final WasmModule? sqlite3;

  /// Lua interpreter module (gopher-lua, Lua 5.1, WASI build).
  /// Lazily compiled.
  final WasmModule? lua;

  /// Default working directory used when [ShellExecOptions.cwd] is omitted.
  final String? workingDirectory;

  /// Host directory exposed to the WASM guest at `/`.
  @override
  final String? sandboxHostPath;

  /// Live user-granted folder. Read at command launch so changing /project
  /// requires neither a shell rebuild nor copying files into the container.
  final LiveProjectMount? projectMount;

  /// Lazily-built matcher for the "inside [sandboxHostPath]" convention
  /// shared with `SandboxedExecutionEnv._map` (gh-1274 review); null when
  /// no host root is configured.
  SandboxHostRoot? _hostRoot;
  bool _hostRootReady = false;

  SandboxHostRoot? get sandboxHostRoot {
    if (!_hostRootReady) {
      _hostRootReady = true;
      final host = sandboxHostPath;
      if (host != null && host.isNotEmpty) _hostRoot = SandboxHostRoot(host);
    }
    return _hostRoot;
  }

  /// Compiles a bundled `assets/wasm/<name>` module on demand (issue #640).
  /// Null when all modules were supplied eagerly (tests).
  final Future<WasmModule> Function(String assetName)? moduleLoader;

  /// Interpreter modules compiled so far, keyed by asset name. A failed
  /// lazy compile is not cached: the next invocation retries. Job-local
  /// clones ([_forJob]) SHARE this map with their parent — it memoizes
  /// immutable compiled modules, not mutable interpreter state, so a
  /// compile paid anywhere (foreground, job, sibling job) is reused
  /// everywhere (gh-1224).
  final Map<String, WasmModule> _lazyModules;

  final http.Client httpClient;

  bool _pythonStdlibReady = false;

  /// Whether the host HTTP bridge modules were materialized into
  /// site-packages (issue #337 AC1).
  bool _pythonBridgeReady = false;

  /// Extracts the bundled CPython standard library into the sandbox at
  /// `/usr/local/lib` (CPython's default WASI prefix) on first use.
  Future<void> _ensurePythonStdlib() async {
    if (_pythonStdlibReady) return;
    final host = sandboxHostPath;
    if (host == null || host.isEmpty) {
      _pythonStdlibReady = true;
      return;
    }
    final marker = io.File('$host/usr/local/lib/python3.14/json/__init__.py');
    if (!marker.existsSync()) {
      final data = await rootBundle.load('assets/wasm/python_stdlib.zip');
      final zip = ZipDecoder().decodeBytes(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      );
      for (final file in zip.files) {
        if (!file.isFile) continue;
        // Archive entries are `lib/python3.14/...`; the WASI build expects the
        // stdlib at /usr/local/lib/python3.14.
        final out = io.File('$host/usr/local/${file.name}');
        await out.parent.create(recursive: true);
        await out.writeAsBytes(file.content as List<int>);
      }
    }
    await _ensurePythonBridge(host);
    _pythonStdlibReady = true;
  }

  /// Materializes the python HTTP bridge modules (issue #337 AC1) into
  /// site-packages: CPython's `site` imports `sitecustomize` at startup and
  /// it patches `http.client`/`urllib3` to route requests through the host
  /// network via [FaHttpBridge] (the WASI build has no sockets and no ssl).
  Future<void> _ensurePythonBridge(String host) async {
    if (_pythonBridgeReady) return;
    final sitePackages = '$host/usr/local/lib/python3.14/site-packages';
    await io.Directory(sitePackages).create(recursive: true);
    await io.File(
      '$sitePackages/fa_http.py',
    ).writeAsString(kFaHttpPy, flush: true);
    await io.File(
      '$sitePackages/sitecustomize.py',
    ).writeAsString(kFaSitecustomizePy, flush: true);
    _pythonBridgeReady = true;
  }

  /// Current working directory of the shell, mutated by the `cd` builtin.
  /// Initialized from [workingDirectory] and persisted across [exec] calls.
  String currentDir;

  /// Variables set by the `export` builtin, persisted across [exec] calls and
  /// visible to later WASM commands and builtins.
  final Map<String, String> shellEnv = <String, String>{};

  late final GitSandboxCommands _git = GitSandboxCommands(this);

  /// Host path for a sandbox-absolute path (public surface for git commands).
  @override
  String hostPathOf(String sandboxPath) => hostPath(sandboxPath);

  /// Resolves a sandbox path against [cwd] (public surface for git commands).
  String resolveSandboxPathFor(String path, String cwd) =>
      resolveSandboxPath(path, cwd);

  /// Current working directory of the shell (public surface for git commands).
  @override
  String get shellCwd => currentDir;

  /// HTTP client used by network builtins (public surface for git commands).
  @override
  http.Client get shellHttpClient => httpClient;

  /// Runs a sandbox command (public surface for git commands, e.g. tar).
  @override
  Future<Result<StageResult, ExecutionError>> runSandboxCommand(
    String command,
    List<String> args,
  ) => runCommand(
    command: command,
    args: args,
    options: null,
    inputSource: null,
    captureStdout: true,
    captureStderr: true,
  );

  Future<Result<StageResult, ExecutionError>> _gitBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) => _git.run(stage, options);

  /// Loads the shell from the Flutter asset bundle.
  ///
  /// The eight light POSIX modules compile eagerly (they back every basic
  /// command); the four heavy interpreters — `python.wasm` (~29 MB),
  /// `qjs.wasm`, `sqlite3.wasm`, `lua.wasm` — do NOT (issue #640):
  /// JIT-compiling them at boot exhausted the Android `untrusted_app` VM
  /// limits (Rust PanicException → black screen). They are compiled on the
  /// first invocation of the respective command via [moduleLoader].
  static Future<WasiSandboxShell> load({
    String? workingDirectory,
    String? sandboxHostPath,
    LiveProjectMount? projectMount,
    http.Client? httpClient,
  }) async {
    Future<WasmModule> loadAsset(String name) async {
      final byteData = await rootBundle.load('assets/wasm/$name');
      final bytes = byteData.buffer.asUint8List(
        byteData.offsetInBytes,
        byteData.lengthInBytes,
      );
      // The bundled WASI binaries are built without SIMD; only enable the
      // baseline SIMD proposal so validation passes on hosts that support it.
      return compileWasmModule(
        bytes,
        config: const ModuleConfig(
          wasmtime: ModuleConfigWasmtime(wasmSimd: false),
        ),
      );
    }

    return WasiSandboxShell(
      coreutils: await loadAsset('coreutils.wasm'),
      rg: await loadAsset('rg.wasm'),
      find: await loadAsset('find.wasm'),
      sed: await loadAsset('sed.wasm'),
      awk: await loadAsset('awk.wasm'),
      tar: await loadAsset('tar.wasm'),
      gzip: await loadAsset('gzip.wasm'),
      zip: await loadAsset('zip.wasm'),
      workingDirectory: workingDirectory,
      sandboxHostPath: sandboxHostPath,
      projectMount: projectMount,
      httpClient: httpClient,
      moduleLoader: loadAsset,
    );
  }

  /// Applets exported by the `coreutils.wasm` multicall binary:
  /// [mobileCoreutilsApplets] from the central registry
  /// (`sandbox_registry.dart`).
  static const Set<String> _coreutilsApplets = mobileCoreutilsApplets;

  /// Shell builtins implemented in Dart ([mobileBuiltinCommands] from the
  /// central registry). These do not need a WASM module and do not increase
  /// the IPA size.
  static const Set<String> _builtinCommands = mobileBuiltinCommands;

  /// Whether [command] can be resolved to a WASM applet or a builtin.
  bool isCommandAvailable(String command) {
    return _coreutilsApplets.contains(command) ||
        mobileModuleCommands.contains(command) ||
        _builtinCommands.contains(command);
  }

  /// Resolves a command to the eagerly compiled module (null for the four
  /// lazily compiled interpreters) and the exact argv that selects it.
  ModuleArgv _resolve(String command) {
    if (_coreutilsApplets.contains(command)) {
      return (module: coreutils, argv: [command]);
    }
    return resolveRegistered(command) ?? (module: coreutils, argv: [command]);
  }

  /// Whether [command] runs the CPython stage (stdlib extraction and the
  /// HTTP bridge attach to it regardless of how the module was compiled).
  static bool _isPythonCommand(String command) =>
      command == 'python' || command == 'python3';

  /// Resolves a stage command to its WASM module, lazily compiling the
  /// heavy interpreter modules on first use (issue #640). A failed lazy
  /// compile surfaces as `Err` with a clear message — the stage maps it to
  /// exit code 1 + stderr, never a host crash.
  Future<Result<WasmModule, String>> _moduleFor(String command) async {
    final resolved = _resolve(command);
    final eager = resolved.module;
    if (eager != null) return Ok(eager);
    final asset = switch (command) {
      'python' || 'python3' => 'python.wasm',
      'qjs' || 'js' => 'qjs.wasm',
      'sqlite3' => 'sqlite3.wasm',
      _ => 'lua.wasm',
    };
    final cached = _lazyModules[asset];
    if (cached != null) return Ok(cached);
    final loader = moduleLoader;
    if (loader == null) {
      return Err('$command: $asset was not compiled (no lazy loader)');
    }
    try {
      debugPrint('[wasm_shell] lazily compiling $asset for $command...');
      return Ok(_lazyModules[asset] = await loader(asset));
    } on Object catch (e) {
      debugPrint('[wasm_shell] lazy compile of $asset failed: $e');
      return Err('$command: failed to load $asset: $e');
    }
  }

  /// Route table: builtin → handler (#1713, the #558 pattern); aliases
  /// (`[`/`test`, `pip`/`pip3`, `xz`/`unxz`, …) get their own entries.
  /// `(s, st, o, src)` = shell, stage, options, inputSource.
  static final Map<String, _BuiltinRoute> _builtinRoutes = {
    'cat': (s, st, o, src) => s.catBuiltin(st, o, src),
    'curl': (s, st, o, src) => s.curlBuiltin(st, o, src),
    'wget': (s, st, o, src) => s.wgetBuiltin(st, o),
    'git': (s, st, o, src) => s._gitBuiltin(st, o),
    'jq': (s, st, o, src) => s.jqBuiltin(st, o, src),
    'yq': (s, st, o, src) => s.yqBuiltin(st, o, src),
    'env': (s, st, o, src) => s.envBuiltin(st, o),
    'test': (s, st, o, src) => s.testBuiltin(st),
    '[': (s, st, o, src) => s.testBuiltin(st),
    'which': (s, st, o, src) => s.whichBuiltin(st),
    'command': (s, st, o, src) => s.commandBuiltin(st),
    'whoami': (s, st, o, src) => s.whoamiBuiltin(),
    'xargs': (s, st, o, src) => s.xargsBuiltin(st, o, src),
    'tr': (s, st, o, src) => s.trBuiltin(st, src),
    'cd': (s, st, o, src) => s.cdBuiltin(st, o),
    'pwd': (s, st, o, src) => s.pwdBuiltin(o),
    'export': (s, st, o, src) => s.exportBuiltin(st),
    'unset': (s, st, o, src) => s.unsetBuiltin(st),
    'grep': (s, st, o, src) => s.grepBuiltin(st, o, src),
    'du': (s, st, o, src) => s.duBuiltin(st, o),
    'stat': (s, st, o, src) => s.statBuiltin(st, o),
    'tac': (s, st, o, src) => s.tacBuiltin(st, o, src),
    'expr': (s, st, o, src) => s.exprBuiltin(st),
    'id': (s, st, o, src) => s.idBuiltin(st),
    'relpath': (s, st, o, src) => s.relpathBuiltin(st, o),
    'diff': (s, st, o, src) => s.diffBuiltin(st, o, src),
    'patch': (s, st, o, src) => s.patchBuiltin(st, o, src),
    'nslookup': (s, st, o, src) => s.nslookupBuiltin(st, o),
    'dig': (s, st, o, src) => s.digBuiltin(st, o),
    'whois': (s, st, o, src) => s.whoisBuiltin(st, o),
    'ssh': (s, st, o, src) => s.sshBuiltin(st, o, src),
    'scp': (s, st, o, src) => s.scpBuiltin(st, o),
    'sftp': (s, st, o, src) => s.sftpBuiltin(st, o, src),
    'tree': (s, st, o, src) => s.treeBuiltin(st, o),
    'file': (s, st, o, src) => s.fileBuiltin(st, o),
    'xz': (s, st, o, src) => s.xzBuiltin(st, o, decompress: false),
    'unxz': (s, st, o, src) => s.xzBuiltin(st, o, decompress: true),
    'bzip2': (s, st, o, src) => s.bzip2Builtin(st, o, decompress: false),
    'bunzip2': (s, st, o, src) => s.bzip2Builtin(st, o, decompress: true),
    'pip': (s, st, o, src) => s._pipBuiltin(st, o),
    'pip3': (s, st, o, src) => s._pipBuiltin(st, o),
  };

  /// Dispatches a builtin command to its Dart implementation.
  Future<Result<StageResult, ExecutionError>> _runBuiltin({
    required Stage stage,
    required ShellExecOptions? options,
    required String? inputSource,
  }) async {
    final handler = _builtinRoutes[stage.command];
    if (handler == null) {
      return Err(
        ExecutionError(
          ExecutionErrorCode.unknown,
          'Unknown builtin: ${stage.command}',
        ),
      );
    }
    final result = await handler(this, stage, options, inputSource);
    final data = result.valueOrNull;
    if (data != null) {
      // WASM stages call this through subscribeStdout. Dart builtins do
      // not, so emit their stream here; writeStageStdout still owns the
      // single accumulated stdout and command-substitution feed.
      if (data.stdout.isNotEmpty && !capture.isActive) {
        options?.onStdout?.call(utf8.decode(data.stdout, allowMalformed: true));
      }
    }
    return result;
  }

  /// Runs either a builtin command or a WASM stage with stdin/source handling.
  Future<Result<StageResult, ExecutionError>> runCommand({
    required String command,
    required List<String> args,
    required ShellExecOptions? options,
    required String? inputSource,
    required bool captureStdout,
    required bool captureStderr,
  }) async {
    if (_builtinCommands.contains(command)) {
      return _runBuiltin(
        stage: Stage(command: command, args: args),
        options: options,
        inputSource: inputSource,
      );
    }
    // Issue #1335: an unadvertised command must fail loudly like the web
    // MemoryShell does, not fall through to coreutils.wasm with an
    // unrecognized argv[0] (silent empty output). The registry sets are the
    // same truth `which` advertises, so execution and `which` now agree.
    if (!isCommandAvailable(command)) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('$command: command not found\n'),
          exitCode: 127,
        ),
      );
    }
    // tar_util.wasm has no `--version` — it exits 1 with a usage error on
    // the version probe (issue #1156 row 9); answer directly instead.
    // Only the long flag: GNU tar's `-V` is `--label`, not a version flag.
    if (command == 'tar' && args.contains('--version')) {
      return Ok(
        StageResult(
          stdout: utf8.encode('tar 1.35 (Fa sandbox)\n'),
          stderr: const [],
          exitCode: 0,
        ),
      );
    }
    // gh-1444 C1: a cat whose operands touch pointer semantics is served
    // by the Dart builtin (the file seam follows `.pointer` siblings; the
    // coreutils.wasm applet cannot). Plain cats keep the applet path so
    // the host-cwd argument projection below keeps applying.
    if (command == 'cat' &&
        await catNeedsPointerSeam(args, options, inputSource)) {
      return _runBuiltin(
        stage: Stage(command: command, args: args),
        options: options,
        inputSource: inputSource,
      );
    }
    final cwd = effectiveCwd(options);
    final cwdArgs = rewriteRelativeArgs(command, args, cwd);
    final effectiveArgs = inputSource != null && command != 'rg'
        ? [...cwdArgs, inputSource]
        : cwdArgs;
    return runStage(
      command: command,
      args: effectiveArgs,
      options: options,
      captureStdout: captureStdout,
      captureStderr: captureStderr,
    );
  }

  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) async {
    final token = options?.cancelToken;
    if (token != null && token.isCancelled) {
      return const Err(ExecutionError(ExecutionErrorCode.aborted, 'aborted'));
    }

    late final ShellScript script;
    try {
      // The WASI shell honors `2>&1`/`>&2` (issue #1156 AC2/AC2b); shells
      // that never did keep the parse-rejection default.
      script = parseShellScript(command, allowFdDuplication: true);
    } on ShellParseException catch (e) {
      return Err(ExecutionError(ExecutionErrorCode.unknown, 'parse error: $e'));
    }

    // One output accumulator per exec: pipelines APPEND to it (POSIX — the
    // output of `echo a; echo b` is both lines, not the last one).
    lastStdout = '';
    lastStderr = '';
    final result = await runShellScript(script, scriptRunner, options);
    if (result.isErr) return Err(result.errorOrNull!);

    return Ok(
      ShellExecResult(
        stdout: lastStdout ?? '',
        stderr: lastStderr ?? '',
        exitCode: result.valueOrNull!,
      ),
    );
  }

  @override
  bool get backgroundJobsSupported => true;

  @override
  Future<Result<ShellJob, ExecutionError>> startShellJob(
    String command, {
    required String id,
    required String logPath,
    ShellExecOptions? options,
  }) async {
    final token = options?.cancelToken;
    final cancelled = cancelledJobError(token);
    if (cancelled != null) {
      return Err(cancelled);
    }
    final requestedCwd = options?.cwd;
    final mounted = projectMount?.liveMountedProjectPath;
    final hasMount = mounted != null && mounted.isNotEmpty;
    final jobCwd = hasMount && requestedCwd == mounted
        ? '/project'
        : requestedCwd ?? (hasMount ? '/project' : '/');
    final jobOptions = jobCwd == requestedCwd
        ? options
        : ShellExecOptions(
            cwd: jobCwd,
            env: options?.env,
            timeout: options?.timeout,
            cancelToken: options?.cancelToken,
            onStdout: options?.onStdout,
            onStderr: options?.onStderr,
            stdinData: options?.stdinData,
            liveStdin: options?.liveStdin,
            jobLogMaxBytes: options?.jobLogMaxBytes,
            onJobLogWarning: options?.onJobLogWarning,
            jobLogRedactor: options?.jobLogRedactor,
          );
    // A host-less shell (unit embeddings) already receives a physical log
    // path. hostPath's guest-root stripping is valid only with a sandbox
    // root (or an actual mount) to project into.
    final hostLogPath = hasMount || (sandboxHostPath?.isNotEmpty ?? false)
        ? hostPath(logPath)
        : logPath;
    final prep = await buildJobLog(id, hostLogPath, jobOptions);
    if (prep.isErr) return Err(prep.errorOrNull!);
    final (:ceiling, :logFile) = prep.valueOrNull!;
    return Ok(
      wireJob(
        command,
        id: id,
        logPath: logPath,
        logFile: logFile,
        ceiling: ceiling,
        options: jobOptions,
        token: token,
      ),
    );
  }

  /// Issue #925: same guarded eager open as LocalShell.startShellJob.
  /// `File.openWrite` under a try/catch is false safety — the open starts
  /// eagerly but its failure is async and unowned, so open-class errors
  /// (missing dir, permissions, ENOSPC) escaped to the zone mid-job.
  Future<Result<io.RandomAccessFile, ExecutionError>> openJobLog(
    String logPath,
  ) async {
    try {
      await io.File(logPath).parent.create(recursive: true);
      return Ok(await io.File(logPath).open(mode: io.FileMode.append));
    } on Object catch (error) {
      return Err(
        ExecutionError(
          ExecutionErrorCode.spawnError,
          'cannot open job log file $logPath: $error',
          cause: error,
        ),
      );
    }
  }

  /// Builds the job over the opened log, wires the cancel token, and
  /// detaches the script run. SandboxShellJob serializes writers
  /// (RandomAccessFile allows one op at a time) and consumes write errors.
  /// [ceiling] is built by the caller before the log opens; [options] still
  /// carries the exec side (cwd/env/timeout) into the job-local run.
  SandboxShellJob wireJob(
    String command, {
    required String id,
    required String logPath,
    required io.RandomAccessFile logFile,
    required JobLogCeiling ceiling,
    required ShellExecOptions? options,
    required CancelToken? token,
  }) {
    final job = SandboxShellJob(
      id: id,
      command: command,
      logPath: logPath,
      logWriter: logFile.writeString,
      ceiling: ceiling,
      applyLogOp: (op) async {
        if (op.offset == null) {
          await logFile.writeString(op.text);
          return;
        }
        // In-place overwrite of the marker+tail region at the advancing
        // offset, truncated to the new region end — the file stays exactly
        // bounded (append-mode RAF honors setPosition/truncate).
        await logFile.setPosition(op.offset!);
        await logFile.writeString(op.text);
        await logFile.truncate(op.offset! + utf8.encode(op.text).length);
      },
      closeLog: () async {
        // Issue #925: a broken log sink must not break the settle path.
        try {
          await logFile.flush();
        } on Object {}
        try {
          await logFile.close();
        } on Object {}
      },
    );
    // An outer abort stops the job too (same contract as the local shell).
    token?.onCancel.then((_) => job.stop());
    unawaited(
      _forJob()
          .exec(
            command,
            options: ShellExecOptions(
              cwd: options?.cwd,
              env: options?.env,
              timeout: options?.timeout,
              cancelToken: job.cancelToken,
              onStdout: job.writeLog,
              onStderr: job.writeLog,
            ),
          )
          .then(job.completeWith),
    );
    return job;
  }

  /// A job-local clone: shares the WASM modules, HTTP client, and sandbox
  /// host path, owns the mutable interpreter state (cwd, shell vars, output
  /// capture stack), so a detached job never clobbers the foreground shell
  /// or a sibling job. The lazy loader and the compiled-module cache are
  /// shared too (gh-1224): dropping them turned every interpreter on the
  /// clone into a permanent `no lazy loader` stub; the cache memoizes
  /// immutable modules, so sharing it keeps compile-once-per-app-run
  /// semantics across foreground and jobs.
  WasiSandboxShell _forJob() {
    final clone = WasiSandboxShell(
      coreutils: coreutils,
      rg: rg,
      find: find,
      sed: sed,
      awk: awk,
      tar: tar,
      gzip: gzip,
      zip: zip,
      python: python,
      qjs: qjs,
      sqlite3: sqlite3,
      lua: lua,
      workingDirectory: currentDir,
      sandboxHostPath: sandboxHostPath,
      projectMount: projectMount,
      httpClient: httpClient,
      moduleLoader: moduleLoader,
      lazyModuleCache: _lazyModules,
    );
    clone.shellEnv.addAll(shellEnv);
    return clone;
  }

  /// Script interpreter callbacks (control flow + command substitution are
  /// implemented once in `shell_script.dart` and shared with MemoryShell).
  late final ShellScriptRunner scriptRunner = ShellScriptRunner(
    runPipeline: (pipeline, options, depth) async {
      final result = await runPipeline(pipeline, options, depth);
      if (result.isErr) return Err(result.errorOrNull!);
      return Ok(result.valueOrNull!.exitCode);
    },
    environment: effectiveEnv,
    setVariable: (name, value) => shellEnv[name] = value,
    capture: capture,
    saveOutputs: () =>
        ShellOutputSnapshot(stdout: lastStdout, stderr: lastStderr),
    restoreOutputs: (snapshot) {
      lastStdout = snapshot.stdout;
      lastStderr = snapshot.stderr;
    },
    allowFdDuplication: true,
  );

  /// Internal: shared across the wasm_shell facade files.
  final ShellOutputCapture capture = ShellOutputCapture();

  /// Internal: shared across the wasm_shell facade files.
  String? lastStdout;

  /// Internal: shared across the wasm_shell facade files.
  String? lastStderr;

  /// Internal: shared across the wasm_shell facade files.
  Future<Result<ShellExecResult, ExecutionError>> runPipeline(
    Pipeline pipeline,
    ShellExecOptions? options, [
    int depth = 0,
  ]) async {
    // Per-execution pipe dir (issue #1156 E3/AC3): stale or concurrent
    // `.fah_pipe_N` files at the sandbox root cross-contaminated jobs and
    // polluted iOS's root — every invocation now owns a unique dir, so
    // pipe state dies with it.
    final pipeDir =
        '/.fah/tmp/pipe-'
        '${DateTime.now().microsecondsSinceEpoch}-${_pipeSeq++}';
    final tempFiles = <io.File>[];
    String? previousOutputFile;
    try {
      for (var i = 0; i < pipeline.stages.length; i++) {
        final outcome = await runPipelineStage(
          pipeline.stages[i],
          index: i,
          isLast: i == pipeline.stages.length - 1,
          options: options,
          depth: depth,
          inputSource: previousOutputFile,
          tempFiles: tempFiles,
          pipeDir: pipeDir,
        );
        if (outcome.isErr) {
          return Err(outcome.errorOrNull!);
        }
        previousOutputFile = '$pipeDir/pipe_$i';
      }
    } finally {
      await cleanup(tempFiles);
      try {
        final dir = io.Directory(hostPath(pipeDir));
        if (await dir.exists()) await dir.delete(recursive: true);
      } on Object {
        // ignore cleanup failures
      }
    }

    return Ok(
      ShellExecResult(
        stdout: lastStdout ?? '',
        stderr: lastStderr ?? '',
        exitCode: lastStageExitCode ?? 0,
      ),
    );
  }

  /// Monotonic discriminator for per-execution pipe dirs (see runPipeline).
  int _pipeSeq = 0;

  /// Expands and runs one pipeline stage, then stores its output into its
  /// redirect target, the accumulator, or the execution's pipe file.
  Future<Result<StageResult, ExecutionError>> runPipelineStage(
    Stage stage, {
    required int index,
    required bool isLast,
    required ShellExecOptions? options,
    required int depth,
    required String? inputSource,
    required List<io.File> tempFiles,
    required String pipeDir,
  }) async {
    // Expand `$VAR`/`$(...)` references at execution time so earlier
    // statements in the same command line (e.g. `export A=1 && echo $A`)
    // are visible, then pathname-expand unquoted glob words against the
    // sandbox fs (gh-1393 WS-1: bash-identical globbing — no match keeps
    // the literal word).
    final expansion = await expandStage(stage, options, depth);
    if (expansion.isErr) {
      return Err(expansion.errorOrNull!);
    }
    final expandedStage = expansion.valueOrNull!;

    final redirects = collectStageRedirects(expandedStage.redirects);
    final input = await stageInputSource(
      redirects,
      inputSource,
      index,
      options,
      tempFiles,
      pipeDir,
    );

    final result = await runCommand(
      command: expandedStage.command,
      args: expandedStage.args,
      options: options,
      inputSource: input,
      captureStdout: true,
      captureStderr: true,
    );
    if (result.isErr) {
      return Err(result.errorOrNull!);
    }
    final data = result.valueOrNull!;
    lastStageExitCode = data.exitCode;

    return finishStage(
      data: data,
      redirects: redirects,
      index: index,
      isLast: isLast,
      options: options,
      tempFiles: tempFiles,
      pipeDir: pipeDir,
    );
  }

  /// Strips the host sandbox root from error text so messages speak the
  /// sandbox paths the agent used (issue #1156 E4).
  String sanitizeSandboxText(String text) {
    final host = sandboxHostPath;
    if (host == null || host.isEmpty) return text;
    var sanitized = text.replaceAll(host, '');
    for (final root in [projectMount?.liveMountedProjectPath]) {
      if (root != null && root.isNotEmpty) {
        sanitized = sanitized.replaceAll(root, '/project');
      }
    }
    return sanitized;
  }

  /// Internal: shared across the wasm_shell facade files.
  int? lastStageExitCode;

  /// Internal: shared across the wasm_shell facade files.
  Future<Result<StageResult, ExecutionError>> runStage({
    required String command,
    required List<String> args,
    required ShellExecOptions? options,
    required bool captureStdout,
    required bool captureStderr,
  }) async {
    final loaded = await _moduleFor(command);
    if (loaded.isErr) {
      // Issue #640: a failed lazy compile of an interpreter must degrade to
      // a normal failed command (exit 1 + stderr), never crash the host.
      final message = loaded.errorOrNull!;
      lastStageExitCode = 1;
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('${sanitizeSandboxText(message)}\n'),
          exitCode: 1,
        ),
      );
    }
    final module = loaded.valueOrNull!;
    final argv = [..._resolve(command).argv, ...args];

    final env = await _stageEnv(command, options);
    if (env.isErr) return Err(env.errorOrNull!);
    final built = await buildStageInstance(
      module: module,
      command: command,
      argv: argv,
      env: env.valueOrNull!,
      captureStdout: captureStdout,
      captureStderr: captureStderr,
    );
    if (built.isErr) {
      final error = built.errorOrNull!;
      // Errors speak sandbox paths, never the host root (issue #1156 E4).
      return Err(
        ExecutionError(
          error.code,
          sanitizeSandboxText(error.message),
          cause: error.cause,
        ),
      );
    }
    final instance = built.valueOrNull!;

    final bridge = _stageBridge(command, captureStdout);
    // gh-1444 AC8: python launches print the platform-libraries warning on
    // every run — the line filter drops it from the captured stderr.
    final noiseFilter = _isPythonCommand(command)
        ? WasiPythonNoiseFilter()
        : null;
    final io = StageIo();
    final stdoutSub = subscribeStdout(
      instance,
      io,
      bridge,
      options?.onStdout,
      captureStdout,
    );
    final stderrSub = subscribeStderr(
      instance,
      io,
      options?.onStderr,
      captureStderr,
      noiseFilter: noiseFilter,
    );
    // Not captured = not subscribed = nothing can arrive: done up front so
    // the drain's quiet window only covers streams that can still emit.
    if (stdoutSub == null) io.stdoutDone = true;
    if (stderrSub == null) io.stderrDone = true;
    final run = await runWasiStart(
      instance,
      io,
      bridge,
      stdoutSub: stdoutSub,
      stderrSub: stderrSub,
      options: options,
    );

    final outcome = resolveStageOutcome(
      callbackError: io.callbackError,
      timedOut: run.timedOut,
      runError: run.runError,
      timeout: run.timeout,
      cancelled: options?.cancelToken?.isCancelled ?? false,
      hasOutput: io.hasOutput,
    );
    if (outcome.isErr) {
      final error = outcome.errorOrNull!;
      // Errors speak sandbox paths, never the host root (issue #1156 E4).
      // gh-1444 AC5: timeout/abort errors carry the captured partial
      // output (tail-capped like LocalShell) so the honest "timed out
      // after Ns" result shows WHERE the command was when the cap hit.
      return Err(
        ExecutionError(
          error.code,
          sanitizeSandboxText(error.message),
          cause: error.cause,
          stdout: _tailCapture(
            utf8.decode(io.stdoutBuffer, allowMalformed: true),
          ),
          stderr: _tailCapture(
            utf8.decode(io.stderrBuffer, allowMalformed: true),
          ),
        ),
      );
    }
    lastStageExitCode = outcome.valueOrNull!;

    // The python noise filter holds back a trailing partial line — flush
    // whatever survives into the captured stderr once the run settled.
    final tail = noiseFilter?.flush();
    if (tail != null && tail.isNotEmpty) {
      io.stderrBuffer.addAll(tail);
    }

    return Ok(
      StageResult(
        stdout: io.stdoutBuffer,
        stderr: io.stderrBuffer,
        exitCode: lastStageExitCode ?? 0,
      ),
    );
  }

  /// Tail-caps a killed stage's captured output for the error fields
  /// (gh-1444 AC5), matching LocalShell's `_captureMax` budget so every
  /// backend inherits the same bounded-retention contract.
  static const _captureMax = 64 * 1024;

  static String _tailCapture(String text) {
    if (text.length <= _captureMax) return text;
    return '…[truncated]${text.substring(text.length - _captureMax)}';
  }

  /// Prepares the stage environment: unpacks the python stdlib on first
  /// python use and exposes pip site-packages to the interpreter.
  Future<Result<Map<String, String>, ExecutionError>> _stageEnv(
    String command,
    ShellExecOptions? options,
  ) async {
    if (!_isPythonCommand(command)) return Ok(effectiveEnv(options));
    try {
      await _ensurePythonStdlib();
    } on Object catch (e) {
      return Err(
        ExecutionError(
          ExecutionErrorCode.unknown,
          'python stdlib setup failed: $e',
        ),
      );
    }
    final env = effectiveEnv(options);
    // Let the interpreter import pip-installed wheels (an explicit user
    // PYTHONPATH, e.g. via `export`, wins).
    env.putIfAbsent('PYTHONPATH', () => _pythonSitePackages);
    return Ok(env);
  }

  /// Python stages route HTTP through the host bridge (issue #337 AC1):
  /// `fa_http` control lines are stripped from the captured stdout and the
  /// requests are served against the real network by [FaHttpBridge].
  FaHttpBridge? _stageBridge(String command, bool captureStdout) {
    final enabled =
        _isPythonCommand(command) &&
        captureStdout &&
        (sandboxHostPath?.isNotEmpty ?? false);
    return enabled
        ? FaHttpBridge(
            sandboxRoot: sandboxHostPath!,
            httpClient: httpClient,
            // gh-1444 AC3: bridged python requests that die on the
            // transport are logged, not just folded into the OSError.
            logFailure: (line) => AppLog.i('bridge', line),
          )
        : null;
  }

  /// Quiet-window stdio drain: waits until no new bytes have arrived for
  /// [_drainQuiet] (or [_drainBudget] elapses — WASM streams may simply
  /// never close), so buffered output of fast-exiting guests is captured
  /// before the subscriptions are cancelled. Skipped entirely once both
  /// streams report done — no window can be swallowed after close.
  static const Duration _drainTick = Duration(milliseconds: 20);
  static const Duration _drainQuiet = Duration(milliseconds: 40);
  static const Duration _drainBudget = Duration(seconds: 2);

  /// Internal: shared across the wasm_shell facade files.
  Future<void> drainStageStdio(StageIo io) async {
    if (io.stdoutDone && io.stderrDone) return;
    final sw = Stopwatch()..start();
    var stableFor = Duration.zero;
    var last = io.stdoutBuffer.length + io.stderrBuffer.length;
    while (stableFor < _drainQuiet && sw.elapsed < _drainBudget) {
      await Future<void>.delayed(_drainTick);
      if (io.stdoutDone && io.stderrDone) return;
      final now = io.stdoutBuffer.length + io.stderrBuffer.length;
      if (now == last) {
        stableFor += _drainTick;
      } else {
        last = now;
        stableFor = Duration.zero;
      }
    }
  }

  /// Parses the exit code from a wasmtime I32Exit trap (the shared grammar
  /// lives in wasm_shell_builtins.dart so the AC7 log-line classifier and
  /// this resolver cannot drift).
  ///
  /// Returns `null` when [error] cannot be parsed as a normal WASI exit.
  static int? _parseExitCode(Object? error) => parseWasiExitCode(error);

  /// Pure post-run outcome resolution for one WASM stage (issue #475).
  ///
  /// Public and static so the CRAP-descent unit tests exercise it without
  /// building a WASM instance. Order is load-bearing: callback errors win,
  /// then timeout, then cancellation, then exit-code resolution.
  static Result<int, ExecutionError> resolveStageOutcome({
    required ExecutionError? callbackError,
    required bool timedOut,
    required Object? runError,
    required Duration timeout,
    required bool cancelled,
    required bool hasOutput,
  }) {
    if (callbackError != null) return Err(callbackError);
    if (timedOut) {
      return Err(
        ExecutionError(ExecutionErrorCode.timeout, 'timeout: $timeout'),
      );
    }
    if (cancelled) {
      return const Err(ExecutionError(ExecutionErrorCode.aborted, 'aborted'));
    }
    final exitCode = _parseExitCode(runError);
    if (exitCode != null) return Ok(exitCode);
    if (!hasOutput) {
      return Err(
        ExecutionError(
          ExecutionErrorCode.unknown,
          runError.toString(),
          cause: runError,
        ),
      );
    }
    // Output was produced but no exit code could be parsed: surface a
    // generic failure instead of the raw trap.
    return Ok(1);
  }

  /// Site-packages directory pip installs into and python imports from
  /// (CPython WASI convention under the `/usr/local` prefix).
  static const _pythonSitePackages = '/usr/local/lib/python3.14/site-packages';

  /// Runs the pip-lite builtin: downloads pure-Python wheels from PyPI in
  /// Dart and unzips them into [_pythonSitePackages] (see `sandbox_pip.dart`).
  Future<Result<StageResult, ExecutionError>> _pipBuiltin(
    Stage stage,
    ShellExecOptions? options,
  ) async {
    final host = sandboxHostPath;
    if (host == null || host.isEmpty) {
      return Ok(
        StageResult(
          stdout: const [],
          stderr: utf8.encode('pip: sandbox filesystem unavailable\n'),
          exitCode: 1,
        ),
      );
    }
    final pip = SandboxPipBuiltins(
      httpClient: httpClient,
      sitePackagesPath: _pythonSitePackages,
      writeBinaryFile: _pipWriteBinary,
      listDirectory: _pipListDirectory,
      readTextFile: _pipReadTextFile,
      removeFile: _pipRemoveFile,
      removeDirectory: _pipRemoveDirectory,
    );
    return builtinOk(await pip.run(stage.args, timeout: options?.timeout));
  }

  Future<void> _pipWriteBinary(String path, List<int> bytes) async {
    final file = hostFile(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  Future<List<SandboxDirEntry>?> _pipListDirectory(String path) async {
    final dir = io.Directory(hostPath(path));
    if (!await dir.exists()) return null;
    final entries = <SandboxDirEntry>[];
    await for (final entity in dir.list(followLinks: false)) {
      entries.add((
        name: p.basename(entity.path),
        isDirectory: entity is io.Directory,
      ));
    }
    return entries;
  }

  Future<String?> _pipReadTextFile(String path) async {
    final file = hostFile(path);
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  Future<void> _pipRemoveFile(String path) async {
    final file = hostFile(path);
    if (await file.exists()) await file.delete();
  }

  Future<void> _pipRemoveDirectory(String path) async {
    final dir = io.Directory(hostPath(path));
    if (await dir.exists()) await dir.delete(recursive: true);
  }
}
