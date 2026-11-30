import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;

import 'package:fa/sandbox/fs_persistence.dart';
import 'package:fa/sandbox/fs_persistence_stub.dart'
    if (dart.library.html) 'fs_persistence_web.dart';
import 'package:fa/sandbox/memory_shell.dart';
import 'package:fa/sandbox/persistent_web_env.dart';
import 'package:fa/sandbox/unload_flush.dart';
import 'package:fa/sandbox/web_shell_http.dart';

/// Creates the execution environment for the current platform.
///
/// On web there is no WASM runtime (the vendored `package:wasm_run` bindings
/// import `dart:ffi`, which cannot compile for the browser), so the agent
/// shell is the pure-Dart [MemoryShell] over an in-memory filesystem. The
/// filesystem is wrapped in a [PersistentWebExecutionEnv] that mirrors every
/// mutation into IndexedDB and restores the last snapshot here — before the
/// `AgentService` is built — so uploaded files (and the agent's own work,
/// including sessions under `/sessions`) survive a page reload.
/// Web has no home directory concept - user-level skill roots do not apply.
String? desktopHomeDir([Map<String, String>? _]) => null;

/// Web counterpart of the io folder env: recents are in-memory here.
Future<ExecutionEnv> createFolderEnv(String cwd) async =>
    MemoryExecutionEnv(cwd: cwd);

Future<ExecutionEnv> createPlatformEnv({
  http.Client? httpClient,
  WebShellHttpRelay? webShellRelay,
  FsSnapshotStore? snapshotStore,
}) async {
  final shell = MemoryShell(
    httpClient: httpClient,
    browserWebShell: true,
    webShellRelay: webShellRelay,
  );
  final env = MemoryExecutionEnv(cwd: '/', shell: shell);
  shell.attach(env);
  final persistent = await PersistentWebExecutionEnv.restore(
    env,
    snapshotStore ?? createFsSnapshotStore(),
  );
  // Shrink the loss window: without this, a panel unload inside the 800 ms
  // debounce silently dropped the last mutations (issue #201). No-op off
  // the web.
  bindUnloadFlush(persistent);
  return persistent;
}

/// `true` when running on a mobile OS that needs the WASM shell sandbox.
bool get isMobile =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

/// `true` when running on Android (the WASM shell sandbox works there).
bool get isAndroidPlatform => defaultTargetPlatform == TargetPlatform.android;

/// `true` when running on iOS (the WASM shell sandbox works there via the
/// statically linked wasm_run library).
bool get isIosPlatform => defaultTargetPlatform == TargetPlatform.iOS;

/// `true` when running on the web.
bool get isWebPlatform => kIsWeb;
