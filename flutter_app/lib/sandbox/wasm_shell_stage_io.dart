import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:path/path.dart' as p;
import 'package:wasm_run/wasm_run.dart';

import 'package:fa/sandbox/glob_expand.dart';
import 'package:fa/sandbox/python_http_bridge.dart';
import 'package:fa/sandbox/wasm_shell_builtins.dart';
import 'wasm_shell.dart';
import 'wasm_shell_paths.dart';
import 'wasm_shell_stages.dart';

typedef RunErrorTimedOutTimeout = ({
  Object? runError,
  bool timedOut,
  Duration timeout,
});

/// Internal: shared across the wasm_shell facade files.
extension WasiShellStageIo on WasiSandboxShell {
  /// Writes a stage's stdout to its `>`/`>>` redirect target, the output
  /// accumulator (last stage), or the execution's pipe file. `2>&1` with a
  /// file target appends [stderrBytes] to the same file.
  Future<void> writeStageStdout(
    List<int> stdoutBytes,
    List<int> stderrBytes,
    StageRedirects redirects, {
    required int index,
    required bool isLast,
    required ShellExecOptions? options,
    required List<io.File> tempFiles,
    required String pipeDir,
  }) async {
    final stdoutFile = redirects.stdoutFile;
    if (stdoutFile != null) {
      final target = resolveSandboxPath(stdoutFile, effectiveCwd(options));
      await _writeRedirectBytes(
        stdoutBytes,
        target,
        append: redirects.appendStdout,
      );
      if (redirects.dupStderrIntoStdout && stderrBytes.isNotEmpty) {
        await _writeRedirectBytes(stderrBytes, target, append: true);
      }
    } else if (isLast) {
      _captureStageStdout(stdoutBytes);
    }
    if (isLast) return;
    await writePipeFile(stdoutBytes, '$index', tempFiles, pipeDir);
  }

  /// Appends the final stage's stdout text to the exec accumulator and the
  /// output capture (command substitution / background-log consumers).
  void _captureStageStdout(List<int> bytes) {
    final text = utf8.decode(bytes, allowMalformed: true);
    if (text.isEmpty) return;
    lastStdout = (lastStdout ?? '') + text;
    capture.feed(text);
    // WASM stages stream through subscribeStdout; only Dart builtins
    // reach this sink without already delivering their output callback.
  }

  /// Writes a stage's stderr to its redirect target or the accumulator.
  /// `>&2`/`1>&2` with a file target appends [stdoutBytes] to the same file.
  Future<void> storeStageStderr(
    List<int> stderrBytes,
    List<int> stdoutBytes,
    StageRedirects redirects, {
    required bool isLast,
    required ShellExecOptions? options,
  }) async {
    final stderrFile = redirects.stderrFile;
    if (stderrFile != null) {
      final target = resolveSandboxPath(stderrFile, effectiveCwd(options));
      await _writeRedirectBytes(
        stderrBytes,
        target,
        append: redirects.appendStderr,
      );
      if (redirects.dupStdoutIntoStderr && stdoutBytes.isNotEmpty) {
        await _writeRedirectBytes(stdoutBytes, target, append: true);
      }
      return;
    }
    final text = utf8.decode(stderrBytes, allowMalformed: true);
    if (isLast && text.isNotEmpty) {
      lastStderr = (lastStderr ?? '') + text;
    }
  }

  /// Directory lister for glob expansion (gh-1393 WS-1): a guest sandbox
  /// path in, its entries out; `null` when the path is not a directory (or
  /// is unreadable — the walker treats that as "no candidates").
  Future<List<GlobEntry>?> globListDir(String guestPath) async {
    final dir = io.Directory(hostPath(guestPath));
    try {
      final entries = <GlobEntry>[];
      await for (final entity in dir.list(followLinks: true)) {
        final name = p.basename(entity.path);
        if (name == '.' || name == '..') continue;
        entries.add(GlobEntry(name, isDir: entity is io.Directory));
      }
      return entries;
    } on Object {
      return null;
    }
  }

  /// Writes [bytes] to a redirect target inside the sandbox. I/O failures
  /// surface as [RedirectWriteError] carrying a clean, sandbox-path-only
  /// message (issue #1156 E2/E4).
  ///
  /// `/dev/null` is a null sink (gh-1393 WS-1): bytes are discarded and
  /// NOTHING materializes — the redirect writer used to create a real
  /// `/dev/null` file (plus its `dev/` parent) in the sandbox root, which
  /// then showed up in listings.
  Future<void> _writeRedirectBytes(
    List<int> bytes,
    String sandboxFile, {
    required bool append,
  }) async {
    if (isNullDevicePath(sandboxFile)) return;
    final file = hostFile(sandboxFile);
    try {
      await file.parent.create(recursive: true);
      if (append) {
        await file.writeAsBytes(bytes, mode: io.FileMode.append);
      } else {
        await file.writeAsBytes(bytes);
      }
    } on io.FileSystemException catch (error) {
      // toString() carries the OS phrase (`Permission denied`) — message
      // alone is just `Cannot open file`.
      throw RedirectWriteError(
        sandboxFile,
        sanitizeSandboxText(error.toString()),
      );
    }
  }

  /// Persists a non-final stage's stdout into the execution's unique pipe
  /// dir (see [runPipeline]); the caller feeds the sandbox path to the
  /// next stage.
  Future<io.File> writePipeFile(
    List<int> bytes,
    String name,
    List<io.File> tempFiles,
    String pipeDir,
  ) async {
    final temp = hostFile('$pipeDir/pipe_$name');
    await temp.parent.create(recursive: true);
    await temp.writeAsBytes(bytes);
    tempFiles.add(temp);
    return temp;
  }

  /// Internal: shared across the wasm_shell facade files.
  Future<void> cleanup(List<io.File> files) async {
    for (final file in files) {
      try {
        if (await file.exists()) await file.delete();
      } on Object {
        // ignore cleanup failures
      }
    }
  }

  /// Builds the WASM instance for one stage, mapping builder failures to a
  /// spawn error.
  Future<Result<WasmInstance, ExecutionError>> buildStageInstance({
    required WasmModule module,
    required String command,
    required List<String> argv,
    required Map<String, String> env,
    required bool captureStdout,
    required bool captureStderr,
  }) async {
    final builder = module.builder(
      wasiConfig: WasiConfig(
        args: argv,
        // `'?'` (and any future special parameter) must not reach the WASI
        // process environment: WASI env names are identifiers.
        env: env.entries
            .where((e) => exportEnvVarName.hasMatch(e.key))
            .map((e) => EnvVariable(name: e.key, value: e.value))
            .toList(),
        preopenedDirs: _stagePreopenedDirs(),
        webBrowserFileSystem: const <String, WasiDirectory>{},
        captureStdout: captureStdout,
        captureStderr: captureStderr,
        inheritStdin: false,
        inheritEnv: false,
        inheritArgs: false,
      ),
    );

    debugPrint('[wasm_shell] building instance for $command...');
    try {
      final instance = await builder.build();
      debugPrint('[wasm_shell] instance built, subscribing to stdio...');
      return Ok(instance);
    } on Object catch (error) {
      debugPrint('[wasm_shell] build failed: $error');
      return Err(
        ExecutionError(
          ExecutionErrorCode.spawnError,
          'Failed to build WASM instance: $error',
          cause: error,
        ),
      );
    }
  }

  /// The sandbox root is preopened at `/` so guests see the workspace FS.
  List<PreopenedDir> _stagePreopenedDirs() {
    final preopenedDirs = <PreopenedDir>[];
    final hostSandbox = sandboxHostPath;
    if (hostSandbox != null && hostSandbox.isNotEmpty) {
      preopenedDirs.add(
        PreopenedDir(wasmGuestPath: '/', hostPath: hostSandbox),
      );
    }
    final mounted = projectMount?.liveMountedProjectPath;
    if (mounted != null && mounted.isNotEmpty) {
      preopenedDirs.add(
        PreopenedDir(wasmGuestPath: '/project', hostPath: mounted),
      );
    }
    return preopenedDirs;
  }

  /// Internal: shared across the wasm_shell facade files.
  StreamSubscription<Uint8List>? subscribeStdout(
    WasmInstance instance,
    StageIo io,
    FaHttpBridge? bridge,
    void Function(String)? onStdout,
    bool captureStdout,
  ) {
    return captureStdout
        ? instance.stdout.listen(
            (chunk) {
              debugPrint('[wasm_shell] stdout chunk: ${chunk.length} bytes');
              final clean = bridge?.filter(chunk) ?? chunk;
              if (clean.isNotEmpty) {
                io.collect(
                  io.stdoutBuffer,
                  Uint8List.fromList(clean),
                  onStdout,
                );
              }
            },
            onDone: () {
              io.stdoutDone = true;
              debugPrint('[wasm_shell] stdout done');
            },
          )
        : null;
  }

  /// Internal: shared across the wasm_shell facade files.
  StreamSubscription<Uint8List>? subscribeStderr(
    WasmInstance instance,
    StageIo io,
    void Function(String)? onStderr,
    bool captureStderr, {
    WasiPythonNoiseFilter? noiseFilter,
  }) {
    return captureStderr
        ? instance.stderr.listen(
            (chunk) {
              debugPrint('[wasm_shell] stderr chunk: ${chunk.length} bytes');
              if (noiseFilter == null) {
                io.collect(io.stderrBuffer, chunk, onStderr);
              } else {
                final clean = Uint8List.fromList(noiseFilter.process(chunk));
                if (clean.isNotEmpty) {
                  io.collect(io.stderrBuffer, clean, onStderr);
                }
              }
            },
            onDone: () {
              io.stderrDone = true;
              debugPrint('[wasm_shell] stderr done');
            },
          )
        : null;
  }

  /// Races the WASI start against the timeout, then drains the stdio
  /// streams (bounded), cancels the subscriptions, disposes the instance
  /// and flushes the bridge tail.
  Future<RunErrorTimedOutTimeout> runWasiStart(
    WasmInstance instance,
    StageIo io,
    FaHttpBridge? bridge, {
    required StreamSubscription<Uint8List>? stdoutSub,
    required StreamSubscription<Uint8List>? stderrSub,
    required ShellExecOptions? options,
  }) async {
    // gh-1444 C5: the flat 30s default killed every fs-wide scan (`find /`,
    // 184 `timeout 0:00:30` lines in one session log). The mobile sandbox
    // default is now 120s — honest timeout text + captured partial output
    // (see resolveStageOutcome/runStage) tell the model what happened.
    final timeout = options?.timeout ?? const Duration(seconds: 120);
    debugPrint('[wasm_shell] starting _start with timeout $timeout...');
    var timedOut = false;
    final timeoutFuture = Future<void>.delayed(timeout, () => timedOut = true);

    Object? runError;
    final runCompleter = Completer<void>();
    try {
      Future<void>(() async {
        try {
          await instance.runWasiStartAsync();
          debugPrint('[wasm_shell] _start completed');
        } on Object catch (e) {
          // gh-1444 AC7: a normal exit status (proc_exit 1/2 — a grep miss,
          // a failing test) is debug noise, not a harness fault; the log
          // line must not say "error" for it (app.log triage greps it).
          debugPrint(wasmStartLogLine(e));
          runError = e;
        } finally {
          if (!runCompleter.isCompleted) runCompleter.complete();
        }
      });
      await Future.any<void>([runCompleter.future, timeoutFuture]);
    } finally {
      // Issue #1156 (the iOS silent-dead mechanism): `_start` completing
      // does not mean the stdio streams have delivered their buffered
      // chunks — cancelling immediately swallows fast-exit output (jq/qjs/
      // echo rows came up empty). Give the streams a bounded quiet window
      // to land their bytes; never wait on a stream that never closes.
      await drainStageStdio(io);
      debugPrint('[wasm_shell] cancelling stdio subscriptions...');
      await stdoutSub?.cancel();
      await stderrSub?.cancel();
      instance.dispose();
    }

    io.stdoutBuffer.addAll(bridge?.flush() ?? const <int>[]);

    debugPrint('[wasm_shell] run finished timedOut=$timedOut error=$runError');
    return (runError: runError, timedOut: timedOut, timeout: timeout);
  }
}
