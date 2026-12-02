

import 'dart:io' as io;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:fa/sandbox/sandbox_host_paths.dart';
import 'package:fa/sandbox/wasm_shell_builtins.dart';
import 'wasm_shell.dart';

/// Internal: shared across the wasm_shell facade files.
extension WasiShellPaths on WasiSandboxShell {
  io.File hostFile(String sandboxPath) => io.File(hostPath(sandboxPath));

/// Internal: shared across the wasm_shell facade files.
  String hostPath(String sandboxPath) {
    final host = sandboxHostPath ?? '';
    final mounted = projectMount?.liveMountedProjectPath;
    if (mounted != null && mounted.isNotEmpty) {
      if (sandboxPath == '/project') return mounted;
      if (sandboxPath.startsWith('/project/')) {
        return '$mounted/${sandboxPath.substring('/project/'.length)}';
      }
      if (sandboxPath == mounted || sandboxPath.startsWith('$mounted/')) {
        return sandboxPath;
      }
    }
    // Idempotent for paths already inside the sandbox host directory: the
    // harness layer hands git/ssh its own *host* cwd (gh-1274), and mapping
    // it again would produce a nested `<sandbox>/<host-path>` mirror. Like
    // SandboxedExecutionEnv._map, a sandbox-virtual path that textually
    // begins with the host root is treated as already mapped; both
    // readings stay inside the sandbox.
    if (sandboxHostRoot?.contains(sandboxPath) ?? false) {
      return sandboxPath;
    }
    final stripped = sandboxPath.startsWith('/')
        ? sandboxPath.substring(1)
        : sandboxPath;
    return host.isEmpty ? stripped : '$host/$stripped';
  }

  /// Effective environment visible to WASM commands, builtins, and variable
  /// expansion: sandbox defaults, persistent `export`ed variables, and any
  /// per-call overrides (later wins).
  Map<String, String> effectiveEnv(ShellExecOptions? options) {
    final cwd = effectiveCwd(options);
    return <String, String>{
      'HOME': '/',
      'PATH': '/bin',
      'PWD': cwd,
      'SHELL': '/bin/sh',
      'TERM': 'dumb',
      'USER': io.Platform.environment['USER'] ?? 'Fa',
      ...shellEnv,
      ...?options?.env,
      // POSIX `$?` (issue #1335): the last completed stage's exit code.
      // Placed after every spread so it always reports the real status; the
      // `env` builtin and the WASI spawn env filter it out.
      '?': '${lastStageExitCode ?? 0}',
    };
  }

  /// Normalizes a sandbox path: collapses `.` and `..` segments and always
  /// returns an absolute path starting at the sandbox root `/`.
  String _normalizeSandboxPath(String path) => normalizeLexicalPath(path);

  /// Effective guest cwd for an exec: the shell-tracked [currentDir],
  /// unless the caller explicitly asked for a DIFFERENT cwd.
  ///
  /// The harness layer reports the *host* sandbox directory as the env cwd
  /// (`/var/mobile/Containers/…/fah_sandbox` on iOS — gh-1274) and passes
  /// it into EVERY `ShellExecOptions` as the exec anchor. Treating that
  /// anchor as a per-exec cwd reset made `cd` a silent no-op across execs
  /// (gh-1393 WS-1): `cd /tmp && qjs run.js` ran the next exec back at the
  /// root. A cwd that maps to the sandbox root `/` IS that anchor — it
  /// keeps the shell-tracked directory (which starts at `/`, so a fresh
  /// shell behaves identically). Any other cwd is an explicit per-exec
  /// request and wins verbatim (mapped host→sandbox when inside the root).
  /// A cwd inside [sandboxHostPath] is mapped back to its sandbox-absolute
  /// form via the shared [SandboxHostRoot] convention — hardened against
  /// trailing separators and symlink/case spelling variants (gh-1274
  /// review); anything outside the sandbox is left unchanged.
  String effectiveCwd(ShellExecOptions? options) {
    var cwd = currentDir;
    final root = sandboxHostRoot;
    final requested = options?.cwd;
    if (requested != null) {
      var mapped = root?.stripToSandboxPath(requested) ?? requested;
      final mounted = projectMount?.liveMountedProjectPath;
      if (mounted != null && mounted.isNotEmpty) {
        if (requested == mounted) {
          mapped = '/project';
        } else if (requested.startsWith('$mounted/')) {
          mapped = '/project/${requested.substring(mounted.length + 1)}';
        }
      }
      if (mapped != '/') cwd = mapped;
    }
    return cwd;
  }

  /// Resolves [path] against [cwd] inside the sandbox, returning an absolute
  /// sandbox path.
  ///
  /// Absolute paths are first mapped through [_toGuestPath]: the harness
  /// projects the sandbox as *host* paths (the env cwd, `write`/`edit`
  /// results, `FileInfo.path` — all under [sandboxHostPath]), and agents
  /// paste those strings into arguments and redirect targets. Left verbatim
  /// they address a path the WASI guest cannot see, so `ls` (which rewrote
  /// its operand) shows a file `cat <absolute>` cannot read — the
  /// file-visibility split of issue #1335.
  String resolveSandboxPath(String path, String cwd) {
    if (path.startsWith('/')) {
      return _normalizeSandboxPath(_toGuestPath(path));
    }
    // A cwd the host-root mapping somehow missed would re-leak host paths
    // into the join; normalize the result through the same mapping.
    return _normalizeSandboxPath(_toGuestPath('$cwd/$path'));
  }

  /// Maps an absolute path into the WASI guest namespace: a host-projection
  /// path under [sandboxHostPath] becomes its sandbox-absolute form
  /// (`<host>/f` → `/f`); guest-side paths pass through unchanged.
  String _toGuestPath(String path) {
    final mounted = projectMount?.liveMountedProjectPath;
    if (mounted != null && mounted.isNotEmpty) {
      if (path == mounted) return '/project';
      if (path.startsWith('$mounted/')) {
        return '/project/${path.substring(mounted.length + 1)}';
      }
    }
    return sandboxHostRoot?.stripToSandboxPath(path) ?? path;
  }

  /// Rewrites relative path arguments to absolute sandbox paths based on
  /// [cwd]. The WASI guest is rooted at `/`, so `cat file.txt` run after
  /// `cd /work` would otherwise look for `/file.txt`. Operand classification
  /// routes through [pathPositionalCommands] / [nonPathFlagValues]
  /// (wasm_shell_builtins.dart, issue #558 family).
  List<String> rewriteRelativeArgs(
    String command,
    List<String> args,
    String cwd,
  ) {
    if (command == 'dd') return _rewriteDdArgs(args, cwd);
    return _rewritePositionalArgs(command, args, cwd);
  }

  /// `dd` uses `if=`/`of=` key=value operands instead of bare paths.
  List<String> _rewriteDdArgs(List<String> args, String cwd) =>
      args.map((arg) => _rewriteDdArg(arg, cwd)).toList();

  List<String> _rewritePositionalArgs(
    String command,
    List<String> args,
    String cwd,
  ) {
    final skipFlags = nonPathFlagValues[command] ?? const <String>{};
    final result = <String>[];
    var positionalIndex = 0;
    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      if (!_isPathArg(args, i, skipFlags)) {
        result.add(arg);
        continue;
      }
      positionalIndex++;
      // sed/awk: the first positional argument is the script, not a path.
      if (_isScriptArg(command, positionalIndex)) {
        result.add(arg);
        continue;
      }
      result.add(maybeRewritePath(command, arg, cwd));
    }
    return result;
  }

  /// Whether args[i] is a positional operand: not a flag and not the value
  /// of a flag listed in [nonPathFlagValues] for this command.
  bool _isPathArg(List<String> args, int i, Set<String> skipFlags) {
    final arg = args[i];
    if (arg.startsWith('-') && arg != '-') return false;
    return !_isFlagValue(args, i, skipFlags);
  }

  bool _isFlagValue(List<String> args, int i, Set<String> skipFlags) =>
      i > 0 && skipFlags.contains(args[i - 1]);

  bool _isScriptArg(String command, int positionalIndex) =>
      positionalIndex == 1 && (command == 'sed' || command == 'awk');

  String _rewriteDdArg(String arg, String cwd) {
    final idx = arg.indexOf('=');
    if (idx <= 0) return arg;
    final key = arg.substring(0, idx);
    if (key != 'if' && key != 'of') return arg;
    final value = arg.substring(idx + 1);
    if (value.isEmpty) return arg;
    return '$key=${resolveSandboxPath(value, cwd)}';
  }

/// Internal: shared across the wasm_shell facade files.
  String maybeRewritePath(String command, String arg, String cwd) {
    if (_isVerbatimArg(arg)) return arg;
    // Absolute operands resolve through resolveSandboxPath too: a
    // host-projection path (the shape the env cwd and file-tool results
    // hand the agent) maps back into the guest namespace instead of
    // reaching the WASI guest verbatim and failing ENOENT there
    // (issue #1335).
    return _rewriteRelativePath(command, arg, cwd);
  }

  /// Operands that must never be touched: empty and the stdin/stdout `-`.
  bool _isVerbatimArg(String arg) => arg.isEmpty || arg == '-';

  String _rewriteRelativePath(String command, String arg, String cwd) {
    // Explicit relative paths are always resolved.
    if (arg.startsWith('./') || arg.startsWith('../')) {
      return resolveSandboxPath(arg, cwd);
    }
    if (pathPositionalCommands.contains(command)) {
      return resolveSandboxPath(arg, cwd);
    }
    return _rewriteExistingPath(command, arg, cwd);
  }

  String _rewriteExistingPath(String command, String arg, String cwd) {
    // Heuristic for commands with mixed argument kinds (e.g. rg, python -c):
    // rewrite a word only when it names an existing file or directory.
    // Anything else (URLs, inline code, patterns) must stay verbatim -
    // rewriting `https://...` inside `python3 -c` used to corrupt it into
    // `https:/...` and break every network call (issue #337).
    final resolved = resolveSandboxPath(arg, cwd);
    if (io.FileSystemEntity.typeSync(hostPath(resolved)) !=
        io.FileSystemEntityType.notFound) {
      return resolved;
    }
    return arg;
  }
}
