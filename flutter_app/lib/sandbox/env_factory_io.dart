import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'package:fa/services/app_log.dart';
import 'package:fa/services/backup_exclusion.dart';
import 'package:fa/services/dap_home.dart';
import 'package:fa/services/project_folder_channel.dart';
import 'package:fa/services/project_mount_env.dart';
import 'package:fa/services/project_mount_store.dart';
import 'package:fa/sandbox/fs_persistence.dart' show FsSnapshotStore;
import 'package:fa/sandbox/fs_persistence_stub.dart'
    if (dart.library.html) 'fs_persistence_web.dart';
import 'package:fa/sandbox/memory_shell.dart';
import 'package:fa/sandbox/persistent_web_env.dart';
import 'package:fa/sandbox/sandbox_host_paths.dart';
import 'package:fa/sandbox/wasm_shell.dart';
import 'package:fa/sandbox/web_shell_http.dart';

/// Creates the execution environment for the current platform.
///
/// Desktop keeps the existing [LocalExecutionEnv] with the host shell. Mobile
/// uses a sandboxed host directory and a WasiSandboxShell backed by
/// MIT-licensed uutils/ripgrep WASM binaries so the agent has a working shell
/// on iOS and Android.
/// The user's home directory on desktop (for user-level skill roots like
/// `~/.claude/skills`, `~/.copilot/skills`); null on mobile/web where those
/// directories do not exist.
///
/// gh-1276 review: the CLI's `homeDirectory()` (`lib/src/cli/cli_config.dart`)
/// falls back to `USERPROFILE` on Windows, where `HOME` is typically unset —
/// the app mirrors that fallback (and `bin/fah.dart`'s `HOME ?? USERPROFILE`
/// order elsewhere) so a Windows desktop build shares the CLI's user store
/// (`%USERPROFILE%/.fah/memory`) instead of silently falling back to a
/// disjoint sandbox-local one. [environment] is injectable for tests.
String? desktopHomeDir([Map<String, String>? environment]) {
  if (kIsWeb || Platform.isAndroid || Platform.isIOS) return null;
  final env = environment ?? Platform.environment;
  if (Platform.isWindows) return env['USERPROFILE'] ?? env['HOME'];
  return env['HOME'] ?? env['USERPROFILE'];
}

/// One shared platform env per process (gh-2573 review, thread 1): on web
/// every live [PersistentWebExecutionEnv] instance persists its own full
/// tree to the SAME snapshot records, so a second instance overwrites the
/// first one's post-restore writes. On IO a shared home is the intent too
/// ("the same persistence home every other app store uses"). The factory
/// therefore hands out THE process env; callers that need an isolated
/// instance (tests, an alternate snapshot store) pass explicit parameters.
Future<ExecutionEnv>? _sharedPlatformEnv;

/// Test isolation for the singleton above: resets the memo so the next
/// createPlatformEnv() builds a fresh env (tests re-point the persistence
/// home per test).
@visibleForTesting
void resetSharedPlatformEnvForTests() {
  _sharedPlatformEnv = null;
}

Future<ExecutionEnv> createPlatformEnv({
  http.Client? httpClient,
  // Browser-only conditional-factory seam. Native/stock/mobile deliberately
  // ignore this value and retain their existing transport.
  WebShellHttpRelay? webShellRelay,
  FsSnapshotStore? snapshotStore,
}) {
  // Explicit parameters = a caller-managed instance; only the implicit
  // app-wide call shares the singleton.
  if (httpClient != null || webShellRelay != null || snapshotStore != null) {
    return _createIsolatedPlatformEnv(
      httpClient: httpClient,
      webShellRelay: webShellRelay,
      snapshotStore: snapshotStore,
    );
  }
  return _sharedPlatformEnv ??= _createIsolatedPlatformEnv();
}

Future<ExecutionEnv> _createIsolatedPlatformEnv({
  http.Client? httpClient,
  // Browser-only conditional-factory seam. Native/stock/mobile deliberately
  // ignore this value and retain their existing transport.
  WebShellHttpRelay? webShellRelay,
  FsSnapshotStore? snapshotStore,
}) async {
  if (kIsWeb) {
    // Fallback for the unlikely case this file is compiled for web; the stub
    // implementation is preferred via conditional import.
    return MemoryExecutionEnv(cwd: '/');
  }

  if (_isMobilePlatform()) {
    return createMobileSandboxEnv(httpClient: httpClient);
  }
  return createDesktopEnv();
}

/// A plain local env rooted at an arbitrary folder: the Files recent-folder
/// quick-jump chips open previously used chat folders (owner call). The
/// web stub returns an in-memory env instead.
Future<ExecutionEnv> createFolderEnv(String cwd) async =>
    LocalExecutionEnv(cwd: cwd);

/// Only reached off-web (the caller's web branch returns first) — safe to
/// touch `Platform`.
bool _isMobilePlatform() => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

/// The Android/iOS branch of [createPlatformEnv]: a sandboxed host directory
/// plus the WASI shell backed by MIT-licensed uutils/ripgrep WASM binaries
/// so the agent has a working shell on mobile.
///
/// Issue #640: if the WASM runtime fails (e.g. a Rust PanicException while
/// JIT-compiling python.wasm inside the Android `untrusted_app` VM limits),
/// the failure used to kill boot before the first frame — a black screen.
/// It now logs a warning and falls back to the pure-Dart [MemoryShell] over
/// a [MemoryExecutionEnv] + [PersistentWebExecutionEnv] (the web shell
/// stack), so the app always boots to the UI.
Future<ExecutionEnv> createMobileSandboxEnv({
  http.Client? httpClient,
  @visibleForTesting
  Future<WasiSandboxShell> Function(
    ProjectMountEnv projectMount,
    String sandboxHostPath,
  )?
  loadShell,
}) async {
  final appDir = await getApplicationDocumentsDirectory();
  final sandbox = Directory('${appDir.path}/fah_sandbox');
  await sandbox.create(recursive: true);
  // Android/iOS have no HOME and a read-only `/`: keep the `~/.dap` hub
  // config inside the sandbox so Settings → Agent network survives restarts.
  dapHomeOverride = sandbox.path;
  // gh-1730 review: `.dap` holds the hub clientSecret (usable directly as a
  // credential) plus the identity/channel keys — on iOS Documents/ rides the
  // default iCloud backup. Create the hub tree eagerly and mark it excluded
  // BEFORE the hub client can write a credential into it (issue #329 E4
  // precedent: key material never leaves the device). Only `.dap` is
  // excluded — sessions and the rest of the sandbox stay restorable.
  final dapDir = Directory('${sandbox.path}/.dap');
  await dapDir.create(recursive: true);
  await excludePathFromBackup(dapDir.path);

  final mountEnv = ProjectMountEnv(LocalExecutionEnv(cwd: sandbox.path));
  final stored = await ProjectMountStore.load(mountEnv);
  if (stored != null) {
    await restoreProjectMount(
      mountEnv,
      stored,
      const ProjectFolderChannelOps(),
    );
  }
  // The same user-granted /project seam as macOS, over the mobile sandbox.
  // This wrapper binds the real local/WASI env once modules are loaded;
  // mounting and unmounting remain live without recreating the shell.
  late final _MobileExecutionEnv mobile;
  try {
    final shell =
        await (loadShell ??
            (projectMount, sandboxHostPath) => WasiSandboxShell.load(
              workingDirectory: '/',
              sandboxHostPath: sandboxHostPath,
              projectMount: projectMount,
              httpClient: httpClient,
            ))(mountEnv, sandbox.path);
    mobile = _MobileExecutionEnv(
      mountEnv,
      LocalExecutionEnv(cwd: sandbox.path, shell: shell),
      null,
      supportsNativeProjectMount: true,
    );
    mountEnv.containerStorage = mobile;
    return mobile;
  } on Object catch (e) {
    final note = 'WASM shell unavailable, falling back to MemoryShell: $e';
    debugPrint('[env_factory] $note');
    AppLog.i('sandbox', note);
    // A restored grant cannot be honored by MemoryShell. Keep its bookmark
    // for the next healthy boot, but never expose a fictitious /project cwd
    // or project-mount prompt in the degraded environment.
    mountEnv.mountedRoot = null;
    final shell = MemoryShell(httpClient: httpClient);
    // Keep the mount metadata in the container root, but attach the live
    // mount decorator above the persistent filesystem. The native-picker
    // gate rejects this degraded backend until WASI can actually honor it.
    final env = MemoryExecutionEnv(cwd: '/', shell: shell);
    shell.attach(env);
    final persistent = await _MobileExecutionEnv.restore(
      mountEnv,
      env,
      createFsSnapshotStore(),
    );
    mobile = persistent;
    mountEnv.containerStorage = persistent;
    return persistent;
  }
}

/// Mobile's persistent container plus a live native `/project` mount.
///
/// The stable mount object is retained by the WASI shell, so changing the
/// picker grant never recreates the shell. [delegate] remains the REAL
/// sandbox filesystem/shell (including persistence); only the explicit
/// `/project` segment maps to the user-granted host directory.
final class _MobileExecutionEnv extends PersistentWebExecutionEnv
    with ForwardingRenamableFs
    implements AppOwnedStorage, ProjectMountHost {
  _MobileExecutionEnv(
    this.mountEnv,
    ExecutionEnv delegate,
    FsSnapshotStore? store, {
    this.supportsNativeProjectMount = false,
  }) : super.shared(delegate, store, const Duration(milliseconds: 800));

  static Future<_MobileExecutionEnv> restore(
    ProjectMountEnv mountEnv,
    ExecutionEnv env,
    FsSnapshotStore store,
  ) => PersistentWebExecutionEnv.restoreSubtype(
    env,
    store,
    (delegate, store, delay) => _MobileExecutionEnv(mountEnv, delegate, store),
  );

  final ProjectMountEnv mountEnv;

  @override
  ProjectMountEnv get projectMount => mountEnv;

  @override
  final bool supportsNativeProjectMount;

  late final SandboxHostRoot _containerRoot = SandboxHostRoot(delegate.cwd);

  @override
  ExecutionEnv get appOwnedStorage => delegate;

  @override
  String get cwd => mountEnv.mountedRoot == null ? delegate.cwd : '/project';

  @override
  String mapPath(String path) {
    // Keep mount metadata and container paths under the real sandbox root;
    // only the explicit virtual mount crosses the user-granted boundary.
    if (path == 'project_mount.json') return path;
    final root = mountEnv.mountedRoot;
    if (root != null && (path == root || path.startsWith('$root/'))) {
      return path;
    }
    if (_containerRoot.contains(path)) return path;
    final mapped = mountEnv.mapPath(path);
    if (mapped != path) return mapped;
    if (path.startsWith('/')) return '${delegate.cwd}$path';
    return path;
  }

  @override
  FutureOr<ShellExecOptions?> mergeExecOptions(ShellExecOptions? options) {
    final root = mountEnv.mountedRoot;
    if (root == null) return options;
    return ShellExecOptions(
      cwd: options?.cwd == null ? root : mapPath(options!.cwd!),
      env: options?.env,
      timeout: options?.timeout,
      cancelToken: options?.cancelToken,
      onStdout: options?.onStdout,
      onStderr: options?.onStderr,
      stdinData: options?.stdinData,
      liveStdin: options?.liveStdin,
    );
  }

  @override
  FutureOr<ShellExecOptions?> mergeJobOptions(ShellExecOptions? options) {
    final root = mountEnv.mountedRoot;
    if (root == null) return options;
    return ShellExecOptions(
      cwd: options?.cwd == null ? root : mapPath(options!.cwd!),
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
  }
}

/// The desktop branch of [createPlatformEnv]: the application-support
/// directory as the container cwd so settings/stores live inside the app
/// sandbox and do not trigger a permission prompt on macOS. Every desktop
/// platform layers the optional project-folder mount on top via
/// [mountedDesktopEnv] (the selector-backed pick on Windows/Linux — the
/// channel/bookmark layer is macOS-only; see [defaultProjectFolderOps]).
Future<ExecutionEnv> createDesktopEnv() async {
  final appDir = await getApplicationSupportDirectory();
  final baseEnv = LocalExecutionEnv(cwd: appDir.path);
  return mountedDesktopEnv(baseEnv);
}

/// The desktop project-folder mount layer over [baseEnv]: restores the
/// persisted mount (access re-granted → [ProjectMountEnv.mountedRoot], or
/// the stale-mount note when access is refused). Bookmark re-granting is
/// macOS-only; Windows/Linux restore directly through the selector ops
/// (no sandbox to re-grant — see [defaultProjectFolderOps]).
Future<ExecutionEnv> mountedDesktopEnv(LocalExecutionEnv baseEnv) async {
  final mountEnv = ProjectMountEnv(baseEnv);
  final stored = await ProjectMountStore.load(baseEnv);
  if (stored == null) return mountEnv;
  await restoreProjectMount(
    mountEnv,
    stored,
    defaultProjectFolderOps() ?? const ProjectFolderChannelOps(),
  );
  return mountEnv;
}

/// Applies a restored mount to [mountEnv]: a granted bookmark exposes the
/// project folder as the mounted root; a refused one surfaces the
/// stale-mount note (public so both branches are table-tested).
void applyStoredMount(
  ProjectMountEnv mountEnv,
  ProjectMountStore stored, {
  required bool granted,
}) {
  if (granted) {
    mountEnv.mountedRoot = stored.path;
  } else {
    mountEnv.mountUnavailable = stored.path;
  }
}

/// Restores a persisted mount. The richer resolved-path grant wins when
/// the host provides it (iOS stale-bookmark container moves): mount and
/// RE-PERSIST the resolved path/bookmark instead of the stale serialized
/// ones; otherwise the legacy bool grant applies (see [applyStoredMount]).
Future<void> restoreProjectMount(
  ProjectMountEnv mountEnv,
  ProjectMountStore stored,
  ProjectFolderOps ops,
) async {
  final resolved = ops is ProjectFolderChannelOps
      ? await ops.startAccessingResolved(stored.bookmark)
      : null;
  if (resolved != null) {
    mountEnv.mountedRoot = resolved.path;
    if (resolved.path != stored.path || resolved.bookmark != stored.bookmark) {
      await ProjectMountStore.save(
        mountEnv,
        path: resolved.path,
        bookmark: resolved.bookmark,
        scoped: stored.scoped,
      );
    }
    return;
  }
  applyStoredMount(
    mountEnv,
    stored,
    granted: await ops.startAccessing(stored.bookmark),
  );
}

/// `true` when running on a mobile OS that needs the WASM shell sandbox.
bool get isMobile => Platform.isAndroid || Platform.isIOS;

/// `true` when running on Android (the WASM shell sandbox works there).
bool get isAndroidPlatform => Platform.isAndroid;

/// `true` when running on iOS (the WASM shell sandbox works there via the
/// statically linked wasm_run library).
bool get isIosPlatform => Platform.isIOS;

/// `true` when running on the web.
bool get isWebPlatform => false;

/// Maps sandbox-absolute paths (`/foo`) into the sandbox host directory for
/// the file tools, so `read`/`write`/`ls`/`edit` agree with the WASM shell's
/// view of `/` as the sandbox root.
///
/// The mapping is idempotent: paths already inside the sandbox host directory
/// pass through unchanged. That matters because this env reports the *host*
/// path as [cwd], so any path derived from values the env itself hands out —
/// `'${env.cwd}/sessions'`, [absolutePath]/[joinPath] results, or
/// [FileInfo.path] from [listDir] — must remain valid input. Without the
/// pass-through, `JsonlSessionRepo(fs: env, sessionsRoot: '${env.cwd}/
/// sessions')` resolved and wrote sessions into a nested
/// `<sandbox>/<sandbox-host-path>/sessions` directory.
///
/// A sandbox-virtual absolute path that textually begins with the host root
/// is indistinguishable from an already-mapped host path and is treated as
/// the latter; both readings stay inside the sandbox, so the sandbox
/// boundary is preserved either way.
final class SandboxedExecutionEnv extends ForwardingFs
    with
        ForwardingBackgroundShell,
        ForwardingShellFlavorReporting,
        ForwardingRangedReadFs,
        ForwardingRenamableFs {
  /// Creates an env mapping sandbox-absolute paths onto [_sandboxRoot],
  /// delegating everything else (relative paths, [exec]) to the delegate.
  SandboxedExecutionEnv(super.delegate, this._sandboxRoot);

  final String _sandboxRoot;

  /// Lazily-built matcher sharing the "inside the sandbox host dir"
  /// convention with the WASM shell (gh-1274 review) so the two mappings
  /// cannot drift apart.
  SandboxHostRoot? _hostRoot;

  @override
  String mapPath(String path) {
    final root = _sandboxRoot;
    if (root.isEmpty) return path;
    final hostRoot = _hostRoot ??= SandboxHostRoot(root);
    if (hostRoot.contains(path)) return path;
    if (path.startsWith('/')) return '$root$path';
    return path;
  }
}
