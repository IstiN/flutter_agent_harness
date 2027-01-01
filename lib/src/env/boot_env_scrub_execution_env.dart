/// [ExecutionEnv] decorator enforcing the per-process boot-env scrub across
/// the shell boundary (gh-2891).
///
/// Wraps any [ExecutionEnv] and removes `fa`'s own per-process boot
/// variables (see [FaBootEnvScrubber]) from child shell environments on BOTH
/// [ExecutionEnv.exec] and [BackgroundShell.startShellJob], so a nested
/// `fa` spawned inside a bash tool call never inherits — and with
/// `FileMode.write` truncates — the parent's live `--log-file`/`FA_LOG_FILE`
/// trace.
///
/// Only the parent's OWN boot values are stripped: an entry in
/// [ShellExecOptions.env] carrying the same value the parent process booted
/// with ([parentBootEnv]) is ambient echo (a lower/upper layer merged the
/// inherited binding back into the per-call map) and dies here, while an
/// entry with a DIFFERENT value is a caller's explicit override
/// (`FA_LOG_FILE=/tmp/child.log fa -p …`, or a per-call `env:` map) and is
/// preserved byte-identically (gh-2891 AC4). Inline `VAR=val cmd`
/// assignments execute inside `sh -c` after process spawn and are beyond
/// any env-map reach by construction.
///
/// Composition: sits directly below [SessionVarsExecutionEnv] /
/// [SecretsExecutionEnv] over the process-backed leaf
/// (`LocalExecutionEnv`/`SandboxedExecutionEnv`), so session correlation
/// and secrets ride ABOVE the scrub and always reach children (AC5). The
/// process leaf itself scrubs the ambient base map
/// (`LocalShell._environment`); this decorator is the chain-level seam and
/// keeps in-memory parity for delegates that cannot reach the ambient map.
///
/// Pure Dart — no `dart:io`: set [caseInsensitive] from
/// `Platform.isWindows` at the wiring site (gh-2891 E1).
library;

import 'dart:async';

import 'boot_env_scrubber.dart';
import 'delegating_execution_env.dart';
import 'execution_env.dart';

/// An [ExecutionEnv] that scrubs `fa`'s per-process boot env vars out of
/// every child shell execution. See the library doc for the contract.
final class BootEnvScrubExecutionEnv extends ForwardingFs
    with
        ForwardingBackgroundShell,
        ForwardingShellFlavorReporting,
        ForwardingRangedReadFs,
        ForwardingRenamableFs {
  /// Creates a decorator over [delegate].
  ///
  /// [parentBootEnv] carries the parent process's own ambient values for
  /// the scrub targets (canonical names → values); only those values are
  /// treated as ambient echo. [vars] selects the scrub tier (default: the
  /// v1 core set [faPerProcessBootEnvVars]); [caseInsensitive] enables
  /// Windows-style key matching.
  BootEnvScrubExecutionEnv(
    super.delegate, {
    Map<String, String> parentBootEnv = const {},
    Set<String> vars = faPerProcessBootEnvVars,
    this.caseInsensitive = false,
  }) : _parentBootEnv = Map.of(parentBootEnv),
       _scrubber = FaBootEnvScrubber(
         vars: vars,
         caseInsensitive: caseInsensitive,
       );

  /// The parent process's own ambient boot values (canonical key → value).
  final Map<String, String> _parentBootEnv;

  final FaBootEnvScrubber _scrubber;

  /// Windows-style case-insensitive key matching (gh-2891 E1).
  final bool caseInsensitive;

  @override
  FutureOr<ShellExecOptions?> mergeExecOptions(ShellExecOptions? options) =>
      _scrubOptions(options);

  @override
  FutureOr<ShellExecOptions?> mergeJobOptions(ShellExecOptions? options) =>
      _scrubOptions(options);

  /// [options] with the ambient echo entries removed; the original
  /// instance forwarded unchanged when there is nothing to strip.
  ShellExecOptions? _scrubOptions(ShellExecOptions? options) {
    final given = options?.env;
    if (given == null || given.isEmpty || _parentBootEnv.isEmpty) {
      return options;
    }
    final echo = <String>{
      for (final entry in given.entries)
        if (_isAmbientEcho(entry.key, entry.value)) entry.key,
    };
    if (echo.isEmpty) return options;
    return ShellExecOptions(
      cwd: options?.cwd,
      env: Map.of(given)..removeWhere((key, _) => echo.contains(key)),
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
  }

  /// Whether [key] carries the parent's own ambient value for a scrub
  /// target — the echo of the binding THIS process consumed at boot, not a
  /// caller's override.
  bool _isAmbientEcho(String key, String value) {
    if (_scrubber.matchedKeys({key: value}).isEmpty) return false;
    final canonical = _scrubber.canonicalName(key);
    final ambient = _parentBootEnv[canonical];
    return ambient != null && ambient == value;
  }
}
