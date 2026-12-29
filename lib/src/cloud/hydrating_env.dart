import '../runtime/drive_engine_client.dart';
import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart' show visibleForTesting;

import '../env/delegating_execution_env.dart';
import '../env/execution_env.dart';
import '../product/fa_product_config.dart';
import 'drive_contract.dart';
import 'drive_sync_engine.dart';
import 'drive_sync_store.dart';

/// gh-2618: `ExecutionEnv` decorator that makes the sandbox "Files = Drive".
///
/// Metadata calls ([listDir], [fileInfo], [exists]) answer from the inner
/// env or from drive placeholders — a placeholder lists/stats with its cloud
/// size/modifiedAt/mime and `contentLocal=false`, and no bytes are ever
/// downloaded for metadata. Content calls ([readTextFile], [readTextLines],
/// [readBinaryFile], [readRange]) on a placeholder hydrate through
/// [DriveSyncEngine.hydrate] first (I1: a failed hydration surfaces as a
/// typed [FileError] carrying the [DriveProviderException] — never silent
/// empty content). Every successful write inside the mount scope is captured
/// into the drive queue (upload/delete); files above the provider size cap
/// stay local-only as `tooLargeForDrive` — never dropped, never uploaded.
///
/// Paths under [sandboxRoot] (default `/sessions`) map onto [driveRoot]
/// (default `/drive`) in the drive namespace; everything outside the mount
/// is a pure passthrough. Constructed with no [engine] (stock Fa) the
/// decorator is byte-identical to its inner env and makes zero drive calls.
final class HydratingEnv extends ForwardingFs
    with
        ForwardingBackgroundShell,
        ForwardingRangedReadFs,
        ForwardingRenamableFs,
        ForwardingExclusiveCreateFs {
  HydratingEnv({
    required ExecutionEnv inner,
    this.engine,
    this.scope,
    this.identity,
    this.sandboxRoot = '/sessions',
    this.driveRoot = '/drive',
    this.containerRoot,
    this.uncontainedAbsoluteIsVirtual = false,
  }) : super(inner);

  /// Null until [wire] (or construction) attaches the sync stack — stock Fa
  /// and the not-yet-signed-in product window are pure passthroughs. The
  /// gh-2631 product bootstrap constructs the decorator at boot (before the
  /// extension registration and the account identity exist) and wires it
  /// once both land, so captures/hydration start only against the real
  /// stack.
  DriveEngineApi? engine;

  /// The mount scope of the wired identity; null until [wire]. Must change
  /// together with [engine] and [identity] (account switch re-scopes the
  /// mount key).
  DriveMountScope? scope;

  /// The account fence captures/hydrations run under; null while signed
  /// out (pure passthrough). Mutable: the bootstrap updates it on
  /// sign-in/sign-out/account switch.
  CloudIdentity? identity;

  /// Wires the decorator onto a ready sync stack (gh-2631). [identity] is
  /// the account whose fence captures/hydrations run under; it may be
  /// updated later via [updateIdentity] (sign-out passes null, which makes
  /// the decorator a pure passthrough again).
  void wire({
    required DriveEngineApi engine,
    required DriveMountScope scope,
    CloudIdentity? identity,
  }) {
    this.engine = engine;
    this.scope = scope;
    this.identity = identity;
    _missingCloudPaths.clear();
    _dropSnapshotCache();
  }

  /// Invoked after every successful capture (an upload or delete enqueued
  /// into the engine queue). The product wiring forwards this to
  /// `DriveSyncController.scheduleFlush` so a captured write reaches the
  /// provider through the flush debounce — without the bridge, only the
  /// pull triggers exist and captured writes sit pending forever
  /// (gh-2631 review PRRT_…D21P: the core cycle never closes).
  void Function()? onCaptured;

  void _notifyCaptured() {
    onCaptured?.call();
  }

  /// Detaches the account fence (sign-out): captures/hydrations stop, the
  /// decorator degrades to a pure passthrough until the next [wire].
  void unwireIdentity() {
    identity = null;
    _missingCloudPaths.clear();
    _dropSnapshotCache();
  }

  final String sandboxRoot;
  final String driveRoot;

  /// Native container directory. When set, host paths under this directory
  /// map to container-relative `/drive/...` paths. `/project` stays local.
  final String? containerRoot;

  /// Mobile sandbox-absolute paths (`/sessions/...`) are virtual and live
  /// under [containerRoot]. Desktop host paths outside the container (the
  /// CLI-shared sessions root) stay local.
  final bool uncontainedAbsoluteIsVirtual;

  /// Files at or above this size defer drive capture until the write burst
  /// goes quiet (or the large-file throttle allows the next upload).
  /// Re-reading/hashing/base64-encoding a multi-MB session JSONL on EVERY
  /// appendFile blocked the web UI for seconds per agent turn.
  static const int kDeferredCaptureThresholdBytes = 512 * 1024;

  /// Quiet window before a large file's deferred capture runs.
  static const Duration kDeferredCaptureDebounce = Duration(seconds: 4);

  /// Minimum spacing between successive large-file captures of one path:
  /// while an agent streams records into a big session, at most one
  /// capture/upload per interval instead of one per append.
  static const Duration kLargeCaptureMinInterval = Duration(seconds: 90);

  /// Hard cap: even a continuous append stream (never quiet for the
  /// debounce window) still gets its big file captured periodically.
  static const Duration kDeferredCaptureMaxWait = Duration(seconds: 120);

  final Map<String, Timer> _deferredCaptureTimers = {};
  final Map<String, DateTime> _lastDeferredCaptureAt = {};
  final Map<String, DateTime> _deferredCaptureSince = {};

  /// Cloud paths whose remote object already returned 404 notFound on hydrate.
  /// Negative-caching prevents repeated 404 hydrate loops (e.g. consumed
  /// ephemeral inbox files) from blocking agent_message / inbox polling behind
  /// the Drive queue. Cleared on local write or re-wire.
  final Set<String> _missingCloudPaths = {};

  bool get _driveWired => engine != null && scope != null && identity != null;

  /// Whether [path] is inside the mounted sandbox tree. The default mount
  /// root is `/sessions`; `sandboxRoot: '/'` mounts the WHOLE sandbox
  /// (`sessions/` + `apps/` + `memory/` + uploads — the owner's whole-sandbox
  /// scope decision) into the single `/drive` namespace.
  static String _posix(String path) => path.replaceAll('\\', '/');

  /// True for the virtual `/project` tree and its host form under
  /// [container]; neither belongs to the Drive-mounted container tree.
  static bool _isProjectPath(String effective, String container) {
    if (_isSelfOrChild(effective, '/project')) return true;
    final projectHost = container.endsWith('/')
        ? '${container}project'
        : '$container/project';
    return _isSelfOrChild(effective, projectHost);
  }

  static bool _isSelfOrChild(String path, String root) =>
      path == root || path.startsWith('$root/');

  /// An absolute POSIX path outside the container is treated as virtual
  /// when [uncontainedAbsoluteIsVirtual] is set; Windows drive paths are not.
  bool _isUncontainedVirtual(String effective) {
    if (!uncontainedAbsoluteIsVirtual) return false;
    if (!effective.startsWith('/')) return false;
    return !RegExp(r'^[a-zA-Z]:/').hasMatch(effective);
  }

  String? _nativeRelative(String path) {
    final root = containerRoot;
    if (root == null) return null;
    final effective = _posix(_effectivePath(path));
    final container = _posix(root);
    if (_isProjectPath(effective, container)) return null;
    if (effective == container) return '';
    final prefix = container.endsWith('/') ? container : '$container/';
    if (effective.startsWith(prefix)) {
      return effective.substring(prefix.length);
    }
    if (_isUncontainedVirtual(effective)) {
      return effective.replaceFirst(RegExp(r'^/+'), '');
    }
    return null;
  }

  bool _inMount(String path) {
    if (!_driveWired) return false;
    if (containerRoot != null) return _nativeRelative(path) != null;
    final effective = _effectivePath(path);
    if (sandboxRoot == '/') return effective.startsWith('/');
    if (effective == sandboxRoot || effective.startsWith('$sandboxRoot/')) {
      return true;
    }
    // The INNER drive-namespace form is ours too (`/drive/sessions/x` — what
    // `absolutePath` hands back for the sessions root). It used to fall
    // through as a passthrough, so every header read of a cloud-only session
    // failed: `session_list_skip … Failed to read session header /drive/…`
    // — and that session quietly vanished from the chat list (4 in one
    // window, 3 in the other).
    final drivePrefix = driveRoot == '/' ? '/' : '$driveRoot/';
    return effective == driveRoot || effective.startsWith(drivePrefix);
  }

  /// Drops a leading drive-root segment: callers address the sandbox both by
  /// its own path (`/sessions/x`) and by the INNER env's mapped path
  /// (`/drive/sessions/x` — `absolutePath`/`mapPath` hand that form back).
  /// Without this the second form resolved to `/drive/drive/sessions/x` and
  /// every aligned lookup silently missed every placeholder.
  String _stripDriveRootSegment(String relative) {
    final segment = driveRoot
        .replaceFirst(RegExp('^/+'), '')
        .replaceAll(RegExp('/+\$'), '');
    if (segment.isEmpty) return relative;
    if (relative == segment) return '';
    final prefixed = '$segment/';
    if (relative.startsWith(prefixed)) {
      return relative.substring(prefixed.length);
    }
    return relative;
  }

  /// Strips trailing separators (`/sessions/x/` → `/sessions/x`), keeping
  /// the filesystem root itself intact.
  static String _withoutTrailingSlash(String path) {
    var trimmed = path;
    while (trimmed.length > 1 && trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  /// FileBrowser addresses the cwd as `.` and children relative to it.
  /// Normalize BOTH forms before testing mount membership: a cloud-only
  /// `uploads` folder can appear in the root but must not fall through to
  /// the local delegate when the user enters it (`No such directory`).
  String _effectivePath(String path) {
    if (path == '.' || path.isEmpty) return delegate.cwd;
    if (path.startsWith('/')) return path;
    final cwd = delegate.cwd;
    return cwd.endsWith('/') ? '$cwd$path' : '$cwd/$path';
  }

  /// The mounted path relative to [sandboxRoot]: `/sessions/a/b.md` →
  /// `a/b.md`; root-mounted `/sessions/a/b.md` → `sessions/a/b.md`.
  String _relativeOf(String path) {
    if (containerRoot != null) {
      return _nativeRelative(path) ?? '';
    }
    final effective = _effectivePath(path);
    if (effective == sandboxRoot) return '';
    final rest = sandboxRoot == '/'
        ? effective
        : effective.substring(sandboxRoot.length);
    // The web messaging fabric preserves the sandbox root spelling
    // `//sessions` for absolute mailbox paths. Strip ALL leading separators;
    // removing only one produces `/drive//sessions/...`, which DrivePath
    // rejects and silently leaves owner inbox writes local-only.
    return rest.startsWith('/') ? rest.replaceFirst(RegExp(r'^/+'), '') : rest;
  }

  /// `<mountRoot>/a/b.md` → `/drive/<relative>` (null when outside the mount
  /// or not a valid drive path — sensitive names, escapes, control
  /// characters).
  DrivePath? _drivePath(String path) {
    final eng = engine;
    final sc = scope;
    if (!_inMount(path) || eng == null || sc == null) return null;
    final relative = _stripDriveRootSegment(_relativeOf(path));
    // Harness bookkeeping is local-only: `.fah` holds bash-job logs and
    // runtime state (75 such files reached the owner's cloud), and the
    // derived `.listing-index.json` is rewritten on every listing, so
    // syncing it re-opens a conflict forever. Both stay out of the mount.
    if (_isServicePath(relative)) return null;
    try {
      return relative.isEmpty
          ? DrivePath.parse(driveRoot)
          : DrivePath.parse('$driveRoot/$relative');
    } on FormatException {
      // DrivePath's portable-name rules (escapes, device names, sensitive
      // names) keep such files local-only: capture and hydration skip them.
      return null;
    }
  }

  /// Exposed for tests: whether [relative] (mount-relative) is local-only
  /// state that never syncs.
  static bool isServicePath(String relative) => _isServicePath(relative);

  /// Whether [relative] (mount-relative) is harness bookkeeping that never
  /// syncs.
  static bool _isServicePath(String relative) {
    if (relative.isEmpty) return false;
    final segments = relative.split('/');
    if (segments.first == '.fah' ||
        segments.first == '.fah-drive' ||
        segments.first == 'tmp') {
      return true;
    }
    // In-app diagnostic log (`logs/app.log`) is rewritten on every debug
    // line. Syncing it uploaded the log and scheduled Drive flushes that
    // hitched scrolling.
    if (segments.first == 'logs') return true;
    final name = segments.last;
    if (name == '.listing-index.json' || name == '.listing-index.json.tmp') {
      return true;
    }
    // Heartbeat/presence churn is ephemeral per-device state, not a Drive
    // document revision. Lease/ownership records still sync for exclusivity.
    if (name == '.heartbeat' || segments.contains('.presence')) return true;
    // Per-DEVICE state, not workspace content: every boot rewrites the
    // device's last active session and host connection, so syncing them
    // manufactured a conflict on each device without the owner touching
    // anything («Conflict — choose a version», count 2 in a fresh incognito
    // window).
    return name == 'last_active_session.json' ||
        name == 'last_connection.json' ||
        name == 'approval_mode.json';
  }

  String _sandboxPath(DrivePath path) {
    final container = containerRoot;
    if (container != null) {
      if (path.isRoot) return container;
      final relative = path.relativePath;
      return container.endsWith('/')
          ? '$container$relative'
          : '$container/$relative';
    }
    if (path.isRoot) return sandboxRoot;
    final relative = path.relativePath;
    return sandboxRoot.endsWith('/')
        ? '$sandboxRoot$relative'
        : '$sandboxRoot/$relative';
  }

  /// Presents the sandbox view: inner env content lives under the drive
  /// namespace (`$driveRoot/...`), callers see `$sandboxRoot/...`.
  @override
  String mapPath(String path) {
    if (!_inMount(path)) return path;
    // Idempotent: callers also address files by the INNER form
    // (`/drive/sessions/x`, what `absolutePath` returned for the sessions
    // root) — prefixing the drive root again produced `/drive/drive/…`,
    // which the inner env does not have ("No such file" on every header
    // read of a cloud-only session).
    final rest = _stripDriveRootSegment(_relativeOf(path));
    if (rest.isEmpty) return driveRoot;
    return '$driveRoot/$rest';
  }

  /// Loads the drive snapshot, or null when drive is not wired.
  /// In-memory metadata cache: `exists`, `fileInfo` and `listDir` answer
  /// placeholder questions from this copy instead of loading (and, on web,
  /// JSON/base64-decoding) the whole drive snapshot on every call. The
  /// engine notifies [_onSnapshotSaved] after every snapshot save it makes,
  /// which drops the copy; the next metadata call reloads it once.
  DriveWorkspaceSnapshot? _cachedSnapshot;
  String? _cachedScopeKey;
  int _cacheEpoch = 0;

  /// Store loads performed by metadata reads (test observability).
  @visibleForTesting
  int debugSnapshotLoads = 0;

  void _onSnapshotSaved(String scopeKey) {
    if (scopeKey != _cachedScopeKey) return;
    _cachedSnapshot = null;
    _cacheEpoch++;
  }

  void _dropSnapshotCache() {
    _cachedSnapshot = null;
    _cachedScopeKey = null;
    _cacheEpoch++;
    final previous = _listenedEngine;
    if (previous != null) previous.removeSnapshotListener(_onSnapshotSaved);
    _listenedEngine = null;
  }

  DriveEngineApi? _listenedEngine;

  Future<DriveWorkspaceSnapshot?> _snapshot() async {
    final eng = engine;
    final sc = scope;
    if (!_driveWired || eng == null || sc == null) return null;
    if (!identical(_listenedEngine, eng)) {
      _dropSnapshotCache();
      eng.addSnapshotListener(_onSnapshotSaved);
      _listenedEngine = eng;
    }
    final cached = _cachedSnapshot;
    if (cached != null && _cachedScopeKey == sc.mountKey) return cached;
    final epoch = _cacheEpoch;
    debugSnapshotLoads++;
    final loaded = await eng.store.load(sc.mountKey);
    // A save that landed while loading makes this copy stale already.
    if (epoch == _cacheEpoch) {
      _cachedSnapshot = loaded;
      _cachedScopeKey = sc.mountKey;
    }
    return loaded;
  }

  /// Tells the engine the local bytes changed, so a pull that started
  /// earlier never writes its stale remote bytes over this mutation.
  void _noteLocalMutation(String path) {
    final eng = engine;
    final drivePath = _drivePath(path);
    if (eng == null || drivePath == null) return;
    eng.noteLocalMutation(drivePath);
  }

  Future<DriveFileState?> _stateFor(DrivePath path) async {
    final snapshot = await _snapshot();
    return snapshot?.files[path.absolute];
  }

  /// True when the drive snapshot holds any entry BELOW [path] — the
  /// evidence that this directory exists in the cloud even though the
  /// platform never stores directories explicitly.
  Future<bool> _hasCloudDescendant(DrivePath path) async {
    final snapshot = await _snapshot();
    if (snapshot == null) return false;
    final prefix = '${path.absolute}/';
    for (final entry in snapshot.files.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      if (_isTombstonedRow(entry.value)) continue;
      return true;
    }
    return false;
  }

  /// True when the snapshot row records a DELETION, not a live object: a
  /// local delete flush and a remote tombstone both keep the row (`synced`,
  /// not dirty) and only clear `remoteSha256`. Such a row is bookkeeping —
  /// never evidence that the path (or its parent directory) exists.
  static bool _isTombstonedRow(DriveFileState state) =>
      state.status == DriveSyncStatus.synced &&
      !state.dirty &&
      state.contentLocal &&
      state.remoteSha256 == null;

  Future<bool> _isPendingDelete(DrivePath path) async {
    final snapshot = await _snapshot();
    if (snapshot == null) return false;
    return snapshot.pending.any(
      (op) => op.delete && op.path.absolute == path.absolute,
    );
  }

  /// True when the path is a placeholder: known to the drive, bytes absent.
  Future<bool> _isPlaceholder(DrivePath path) async {
    if (_missingCloudPaths.contains(path.absolute)) return false;
    if (await _isPendingDelete(path)) return false;
    final state = await _stateFor(path);
    if (state == null) return false;
    if (!state.contentLocal) return true;
    // A remote tombstone keeps a synced row but clears remoteSha256. Only a
    // row with a proven remote content hash may be re-hydrated after local
    // cache loss — otherwise deleted files would resurrect.
    if (state.remoteSha256 == null) return false;
    final local = await delegate.exists(path.absolute);
    return !(local.isOk && local.valueOrNull == true);
  }

  /// Hydrates a placeholder through the engine before content is read (I1).
  /// Directory placeholders have no bytes — reads never hydrate them (a
  /// directory "read" is a listing, answered from metadata).
  Future<Result<void, FileError>> _hydrateBeforeRead(DrivePath path) async {
    final eng = engine!;
    final sc = scope!;
    // Local bytes win, and checking them must not wait for the drive
    // worker's snapshot. On web that snapshot is an RPC into the drive
    // worker; while a flush/upload is in flight (15–70 s in the owner's
    // logs) the RPC queues behind it and opening a session stalled for
    // ~18 s even though the session file was already local.
    final present = await delegate.exists(mapPath(_sandboxPath(path)));
    if (present.isOk && present.valueOrNull == true) return const Ok(null);
    final state = await _stateFor(path);
    if (state == null || state.isDirectory) return const Ok(null);
    if (await _isPendingDelete(path)) return const Ok(null);
    if (_missingCloudPaths.contains(path.absolute)) {
      return Err(
        FileError(
          FileErrorCode.notFound,
          'drive hydration skipped: cached notFound',
          path: _sandboxPath(path),
        ),
      );
    }
    // Local bytes win: a file this device already holds is what the read
    // below returns anyway. A snapshot row may still call it a placeholder
    // (a local capture that has not landed in the snapshot yet, or a pull
    // racing it) — hydrating then serialized the read behind the engine's
    // queue (a multi-MB session flush ran 17s and opening a running child's
    // session waited 23s for nothing).
    if (state.contentLocal) {
      // A stale cache claim is not proof of bytes. Let the engine's own
      // self-heal re-download when the inner file disappeared; otherwise
      // listing shows nothing and the read dies with a plain notFound.
      // remoteSha256==null is the deleted fence: keep the local notFound.
      if (state.remoteSha256 == null) return const Ok(null);
    }
    try {
      await eng.hydrate(sc, identity!, path);
      return const Ok(null);
    } on FileError catch (error) {
      // Local create/write failures cross the engine as getOrThrow(). Keep
      // their type/code at the env boundary and never expose empty content.
      return Err(
        FileError(
          error.code,
          'drive hydration failed: ${error.message}',
          path: _sandboxPath(path),
          cause: error,
        ),
      );
    } on DriveProviderException catch (error) {
      await _noteHydrateProviderFailure(path, error);
      return Err(
        FileError(
          FileErrorCode.unknown,
          'drive hydration failed: ${error.kind.name} — ${error.message}',
          path: _sandboxPath(path),
          cause: error,
        ),
      );
    }
  }

  /// Records a provider failure while hydrating [path]: caches remote
  /// notFound, quietly drops stale ephemeral inbox placeholders, and logs
  /// every other failure.
  Future<void> _noteHydrateProviderFailure(
    DrivePath path,
    DriveProviderException error,
  ) async {
    // Ephemeral agent inbox files are consumed and deleted locally before
    // cloud replication settles; avoid spamming console on expected 404s.
    final sandboxPath = _sandboxPath(path);
    if (error.kind.name == 'notFound') {
      _missingCloudPaths.add(path.absolute);
    }
    final isEphemeralInboxNotFound =
        error.kind.name == 'notFound' &&
        sandboxPath.contains('/messages/') &&
        sandboxPath.contains('/inbox/');
    if (isEphemeralInboxNotFound) {
      // Remove the stale 0-byte local placeholder so future peek()/drain()
      // calls do not repeatedly stall waiting on dead Drive 404s.
      try {
        await delegate.remove(sandboxPath, force: true);
      } on Object {
        // Best-effort cleanup.
      }
    } else {
      // The exact reason a session cannot be read — without this a chat
      // silently drops out of the list («session_list_skip») and the other
      // device shows one chat fewer.
      // ignore: avoid_print
      print(
        '[fah][drive] hydrate failed for $sandboxPath: '
        '${error.kind.name} — ${error.message}',
      );
    }
  }

  // ── metadata: placeholders answer without bytes ──

  @override
  Future<Result<bool, FileError>> exists(String path) async {
    final drivePath = _drivePath(_withoutTrailingSlash(path));
    if (drivePath != null && await _isPlaceholder(drivePath)) {
      return const Ok(true);
    }
    // A directory that exists ONLY in the cloud has no entry of its own (the
    // platform keeps directories implicit): its placeholders below ARE the
    // evidence. Without this the session repo's root guard answered "no
    // sessions root" and the tree was never walked.
    if (drivePath != null && await _hasCloudDescendant(drivePath)) {
      return const Ok(true);
    }
    return delegate.exists(mapPath(path));
  }

  @override
  Future<Result<FileInfo, FileError>> fileInfo(String path) async {
    final aligned = _withoutTrailingSlash(path);
    final drivePath = _drivePath(aligned);
    if (drivePath == null) return delegate.fileInfo(path);
    final inner = await delegate.fileInfo(mapPath(path));
    final state = await _stateFor(drivePath);
    if (inner.isOk) return _presentCloudFileInfo(inner, state);
    return _missingCloudFileInfo(aligned, drivePath, inner, state);
  }

  Result<FileInfo, FileError> _presentCloudFileInfo(
    Result<FileInfo, FileError> inner,
    DriveFileState? state,
  ) {
    if (state == null || !state.contentLocal) return inner;
    return Ok(_withCloudMtime(inner.valueOrNull!, state));
  }

  Future<Result<FileInfo, FileError>> _missingCloudFileInfo(
    String aligned,
    DrivePath drivePath,
    Result<FileInfo, FileError> inner,
    DriveFileState? state,
  ) async {
    if (state != null &&
        (!state.contentLocal || state.remoteSha256 != null) &&
        !await _isPendingDelete(drivePath)) {
      // The inner stat already failed: a stale contentLocal claim must
      // still expose the cloud file, never a false «not found». A queued
      // delete is the opposite case: the old name must stay gone.
      return Ok(_placeholderInfo(aligned, state));
    }
    // Cloud-only directory: no inner counterpart, no entry of its own.
    if (await _hasCloudDescendant(drivePath)) {
      return Ok(_directoryPlaceholder(aligned));
    }
    return inner;
  }

  @override
  Future<Result<List<FileInfo>, FileError>> listDir(String path) async {
    // Callers legitimately probe with a trailing slash
    // (`/sessions/<dir>/`): a `DrivePath` rejects the empty final segment, so
    // the aligned lookup silently fell back to the inner env and reported
    // «No such directory» for a directory that exists only in the cloud.
    final aligned = _withoutTrailingSlash(path);
    final drivePath = _drivePath(aligned);
    if (drivePath == null) return delegate.listDir(mapPath(path));
    final snapshot = await _snapshot();
    if (snapshot == null) return delegate.listDir(mapPath(path));
    final inner = await delegate.listDir(mapPath(path));
    final children = <String, FileInfo>{
      if (inner.isOk)
        for (final info in inner.valueOrNull!) info.name: info,
    };
    final prefix = '${drivePath.absolute}/';
    final pendingDeletes = snapshot.pending
        .where((op) => op.delete)
        .map((op) => op.path.absolute)
        .toSet();
    // A directory that exists ONLY in the cloud has no inner counterpart, so
    // a failed inner listing is not a failure of this call: the platform
    // keeps directories implicit (gh-2618) and the entries below ARE the
    // directory. Without this the session repo logged «No such directory»
    // for every cloud-only session folder and rendered an empty list.
    var cloudOnly = false;
    for (final entry in snapshot.files.entries) {
      if (!entry.key.startsWith(prefix) ||
          pendingDeletes.contains(entry.key) ||
          _missingCloudPaths.contains(entry.key) ||
          _isTombstonedRow(entry.value)) {
        continue;
      }
      cloudOnly = true;
      _mergeCloudChild(
        children,
        aligned: aligned,
        relative: entry.key.substring(prefix.length),
        state: entry.value,
        inner: inner,
      );
    }
    if (cloudOnly || children.isNotEmpty) {
      final infos = children.values.toList()
        ..sort((a, b) => a.name.compareTo(b.name));
      return Ok(infos);
    }
    return inner;
  }

  void _mergeCloudChild(
    Map<String, FileInfo> children, {
    required String aligned,
    required String relative,
    required DriveFileState state,
    required Result<List<FileInfo>, FileError> inner,
  }) {
    if (relative.isEmpty) return;
    final separator = relative.indexOf('/');
    if (separator >= 0) {
      // A cloud descendant proves its intermediate directory even when a
      // stale contentLocal row has no inner counterpart.
      final segment = relative.substring(0, separator);
      children.putIfAbsent(
        segment,
        () => _directoryPlaceholder('$aligned/$segment'),
      );
      return;
    }
    final local = children[relative];
    if (state.contentLocal && inner.isOk && local != null) {
      children[relative] = _withCloudMtime(local, state);
      return;
    }
    if (!state.contentLocal || state.remoteSha256 != null) {
      // contentLocal is a cache claim, not a reason to hide a cloud row.
      children[relative] = _placeholderInfo('$aligned/$relative', state);
    }
  }

  /// gh-2631 R5.3: a directory placeholder presents as a directory — the
  /// Files row renders a folder, never a zero-byte file.
  /// [info] carries the CLOUD modification time when the drive knows it: a
  /// hydration write stamps «now», which made the session list read
  /// «сейчас» for every synced conversation.
  FileInfo _withCloudMtime(FileInfo info, DriveFileState state) {
    final cloud =
        state.modifiedAt?.millisecondsSinceEpoch ??
        state.lastSyncedAt?.millisecondsSinceEpoch;
    if (cloud == null || cloud == info.mtimeMs) return info;
    return FileInfo(
      name: info.name,
      path: info.path,
      kind: info.kind,
      size: info.size,
      mtimeMs: cloud,
    );
  }

  FileInfo _placeholderInfo(String sandboxPath, DriveFileState state) =>
      FileInfo(
        name: sandboxPath.split('/').last,
        path: sandboxPath,
        kind: state.isDirectory ? FileKind.directory : FileKind.file,
        size: state.size ?? 0,
        mtimeMs:
            state.modifiedAt?.millisecondsSinceEpoch ??
            state.lastSyncedAt?.millisecondsSinceEpoch ??
            0,
      );

  /// A cloud-only intermediate directory: synthesized from the placeholder
  /// paths below it (the platform keeps directories implicit — no entry of
  /// its own), so a fresh device sees the tree instead of «No such
  /// directory».
  FileInfo _directoryPlaceholder(String sandboxPath) => FileInfo(
    name: sandboxPath.split('/').last,
    path: sandboxPath,
    kind: FileKind.directory,
    size: 0,
    mtimeMs: 0,
  );

  // ── content: hydrate placeholders first (I1) ──

  @override
  Future<Result<String, FileError>> readTextFile(String path) =>
      _readThen(() => delegate.readTextFile(mapPath(path)), path);

  @override
  Future<Result<List<String>, FileError>> readTextLines(
    String path, {
    int? maxLines,
  }) => _readThen(
    () => delegate.readTextLines(mapPath(path), maxLines: maxLines),
    path,
  );

  @override
  Future<Result<Uint8List, FileError>> readBinaryFile(String path) =>
      _readThen(() => delegate.readBinaryFile(mapPath(path)), path);

  @override
  Future<Result<Uint8List, FileError>> readRange(
    String path,
    int start,
    int end,
  ) => _readThen(
    () => switch (delegate) {
      final RangedReadFileSystem ranged => ranged.readRange(
        mapPath(path),
        start,
        end,
      ),
      _ => Future.value(
        Err(
          FileError(
            FileErrorCode.notSupported,
            'readRange not supported by $delegate',
            path: path,
          ),
        ),
      ),
    },
    path,
  );

  Future<Result<T, FileError>> _readThen<T>(
    Future<Result<T, FileError>> Function() read,
    String path,
  ) async {
    final drivePath = _drivePath(path);
    if (drivePath != null) {
      final hydrated = await _hydrateBeforeRead(drivePath);
      if (hydrated.isErr) return Err(hydrated.errorOrNull!);
    }
    return read();
  }

  // ── write capture (T4) ──

  @override
  Future<Result<void, FileError>> writeFile(String path, String content) =>
      _captureWrite(path, () => delegate.writeFile(mapPath(path), content));

  @override
  Future<Result<void, FileError>> appendFile(String path, String content) =>
      _captureWrite(path, () => delegate.appendFile(mapPath(path), content));

  @override
  Future<Result<void, FileError>> writeBinaryFile(
    String path,
    Uint8List content,
  ) => _captureWrite(
    path,
    () => delegate.writeBinaryFile(mapPath(path), content),
  );

  /// Forwards the write, then captures the resulting file content into the
  /// drive queue. Capture failures surface as [FileError] with the typed
  /// cause — the local write itself stays (never dropped).
  Future<Result<void, FileError>> _captureWrite(
    String path,
    Future<Result<void, FileError>> Function() write,
  ) async {
    final result = await write();
    if (!result.isOk) return result;
    final dp = _drivePath(path);
    if (dp != null) _missingCloudPaths.remove(dp.absolute);
    _noteLocalMutation(path);
    // Enqueueing takes only the engine's short store mutex — never the
    // network — so awaiting capture keeps the outbox durable before the
    // write returns without waiting behind a flush/pull/hydrate download.
    final capture = await _captureAfterWrite(path);
    if (capture != null) return Err(capture);
    return result;
  }

  /// Immediate capture for small files (tests and regular files keep the
  /// existing synchronous-capture contract); large files are coalesced and
  /// debounced so an append storm (session JSONL streaming) never reads,
  /// hashes, base64-encodes and stores the whole multi-MB file per append.
  Future<FileError?> _captureAfterWrite(String path) async {
    if (!_driveWired) return null;
    final dp = _drivePath(path);
    if (dp == null) return null;
    // Normalize relative paths (e.g. `generated/voice/<sid>/events.jsonl`
    // without a leading `/`) via DrivePath.absolute (`/drive/...`) so
    // deferred-capture classification never misses relative writes.
    final normalized = dp.absolute;
    // Session JSONL logs, inter-agent messaging/subagent metadata, and
    // voice WAV archives live on the critical path of voice/agent turns:
    // coalesce them through deferred capture so a long Drive flush never
    // blocks agent_message (39s) or session IO (30s timeout).
    final isSessionJsonl =
        normalized.endsWith('.jsonl') && normalized.contains('/sessions/');
    final isVoiceArchive = normalized.contains('/generated/voice/');
    // Inbox files and subagent registry writes are on the agent_message
    // critical path. Awaiting Drive capture here delayed voice->main
    // handoff (~15s) and main->voice replies (~14s).
    final isMessaging =
        normalized.contains('/messages/') || normalized.contains('/subagents/');
    if (isSessionJsonl || isVoiceArchive || isMessaging) {
      _scheduleDeferredCapture(path);
      return null;
    }
    final info = await delegate.fileInfo(mapPath(path));
    final size = info.valueOrNull?.size ?? 0;
    if (size >= kDeferredCaptureThresholdBytes) {
      _scheduleDeferredCapture(path);
      return null;
    }
    return _captureUpload(path);
  }

  void _scheduleDeferredCapture(String path) {
    // A new write restarts the quiet window instead of letting the timer
    // from the FIRST append fire mid-stream and re-read the whole 17 MB
    // session JSONL while the agent is still streaming.
    _deferredCaptureTimers.remove(path)?.cancel();
    final now = DateTime.now();
    final since = _deferredCaptureSince.putIfAbsent(path, () => now);
    final last = _lastDeferredCaptureAt[path];
    var delay = kDeferredCaptureDebounce;
    if (last != null) {
      final remaining = kLargeCaptureMinInterval - now.difference(last);
      if (remaining > delay) delay = remaining;
    }
    final maxWait = kDeferredCaptureMaxWait - now.difference(since);
    if (maxWait < delay) delay = maxWait.isNegative ? Duration.zero : maxWait;
    print(
      '[fah][drive] deferred capture scheduled $path in ${delay.inMilliseconds}ms',
    );
    _deferredCaptureTimers[path] = Timer(delay, () {
      _deferredCaptureTimers.remove(path);
      _deferredCaptureSince.remove(path);
      if (!_driveWired) return;
      print('[fah][drive] deferred capture firing $path');
      unawaited(_runDeferredCapture(path));
    });
  }

  Future<void> _runDeferredCapture(String path) async {
    _lastDeferredCaptureAt[path] = DateTime.now();
    try {
      await _captureUpload(path);
    } on Object catch (error) {
      // The next write/flush retries; a background capture must never
      // surface as an unhandled async error.
      // ignore: avoid_print
      print('[fah][drive] deferred capture failed for $path: $error');
    }
  }

  Future<FileError?> _captureUpload(String sandboxPath) async {
    final eng = engine;
    final sc = scope;
    final drivePath = _drivePath(sandboxPath);
    if (!_driveWired || eng == null || sc == null || drivePath == null) {
      return null;
    }
    try {
      return await _captureUploadBytes(eng, sc, sandboxPath, drivePath);
    } on DriveProviderException catch (error) {
      return _captureFailure(
        sandboxPath,
        '${error.kind.name} — ${error.message}',
        cause: error,
      );
    } on FormatException catch (error) {
      return _captureFailure(sandboxPath, error.message, cause: error);
    }
  }

  Future<FileError?> _captureUploadBytes(
    DriveEngineApi eng,
    DriveMountScope sc,
    String sandboxPath,
    DrivePath drivePath,
  ) async {
    final content = await delegate.readBinaryFile(mapPath(sandboxPath));
    if (!content.isOk) return null; // vanished between write and capture
    final bytes = content.valueOrNull!;
    if (bytes.length > eng.provider.capabilities.maxFileBytes) {
      // Visible in the console: this file never reaches the other device,
      // and «why is that session missing» had no trace before.
      // ignore: avoid_print
      print(
        '[fah][drive] ${drivePath.absolute}: tooLargeForDrive '
        '(${bytes.length} bytes > ${eng.provider.capabilities.maxFileBytes}) '
        '— stays local to this device',
      );
      await eng.markTooLarge(sc, identity!, drivePath, bytes.length);
      return null;
    }
    await eng.enqueueUpload(sc, identity!, drivePath, bytes, writeLocal: false);
    _notifyCaptured();
    return null;
  }

  FileError _captureFailure(
    String sandboxPath,
    String detail, {
    Object? cause,
  }) => FileError(
    FileErrorCode.unknown,
    'drive capture failed: $detail',
    path: sandboxPath,
    cause: cause,
  );

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) async {
    _deferredCaptureTimers.remove(path)?.cancel();
    _deferredCaptureSince.remove(path);
    final result = await delegate.remove(
      mapPath(path),
      recursive: recursive,
      force: force,
    );
    final eng = engine;
    final sc = scope;
    final drivePath = _drivePath(path);
    if (!_driveWired || eng == null || sc == null || drivePath == null) {
      return result;
    }
    _noteLocalMutation(path);
    Future<Result<void, FileError>> captureDelete() async {
      try {
        if (!result.isOk) {
          // A cloud-only placeholder has no local bytes to remove. It still
          // needs a durable Drive tombstone; a genuinely unknown/stale path
          // retains the delegate's original notFound result.
          if (result.errorOrNull?.code != FileErrorCode.notFound) return result;
          final state = await _stateFor(drivePath);
          if (state == null || await _isPendingDelete(drivePath)) return result;
        }
        await eng.enqueueDelete(sc, identity!, drivePath, removeLocal: false);
        _notifyCaptured();
        return const Ok(null);
      } on DriveProviderException catch (error) {
        return Err(
          FileError(
            FileErrorCode.unknown,
            'drive delete capture failed: ${error.kind.name} — ${error.message}',
            path: path,
            cause: error,
          ),
        );
      }
    }

    // Delete capture only takes the short store mutex (see _captureWrite).
    return captureDelete();
  }

  /// Captured as upload(new) + delete(old) — the platform provider declares
  /// `move: false`, so the queue never needs a dedicated move verb (the
  /// engine has no move operation and the interface keeps its shape).
  @override
  Future<Result<void, FileError>> renamePath(String from, String to) async {
    _deferredCaptureTimers.remove(from)?.cancel();
    _deferredCaptureTimers.remove(to)?.cancel();
    _deferredCaptureSince.remove(from);
    _deferredCaptureSince.remove(to);
    final result = await _delegateRename(from, to);
    if (!result.isOk) return result;
    _noteLocalMutation(from);
    _noteLocalMutation(to);
    // Rename capture only takes the short store mutex (see _captureWrite).
    final failure = await _captureRename(from, to);
    if (failure != null) return Err(failure);
    return result;
  }

  Future<Result<void, FileError>> _delegateRename(String from, String to) {
    return switch (delegate) {
      final RenamableFileSystem renamable => renamable.renamePath(
        mapPath(from),
        mapPath(to),
      ),
      _ => Future.value(
        Err(
          FileError(
            FileErrorCode.notSupported,
            'renamePath not supported by $delegate',
            path: from,
          ),
        ),
      ),
    };
  }

  /// `null` → nothing to capture (unwired or both sides outside the mount);
  /// a [FileError] replaces the passthrough result.
  Future<FileError?> _captureRename(String from, String to) async {
    final eng = engine;
    final sc = scope;
    if (!_driveWired || eng == null || sc == null) return null;
    final fromPath = _drivePath(from);
    final toPath = _drivePath(to);
    if (fromPath == null && toPath == null) return null;
    try {
      return await _captureRenameArms(eng, sc, from, to, fromPath, toPath);
    } on DriveProviderException catch (error) {
      return FileError(
        FileErrorCode.unknown,
        'drive rename capture failed: ${error.kind.name} — ${error.message}',
        path: from,
        cause: error,
      );
    }
  }

  /// At least one side is inside the mount: capture what applies.
  Future<FileError?> _captureRenameArms(
    DriveEngineApi eng,
    DriveMountScope sc,
    String from,
    String to,
    DrivePath? fromPath,
    DrivePath? toPath,
  ) async {
    final content = await delegate.readBinaryFile(mapPath(to));
    if (!content.isOk) return null; // vanished between rename and capture
    final bytes = content.valueOrNull!;
    if (toPath != null) {
      await _enqueueOrMark(eng, sc, toPath, bytes);
    }
    // Notify BEFORE the delete arm: once the upload is queued its flush
    // must not depend on the delete succeeding — a throwing delete (engine
    // env remove failure) would otherwise swallow the trigger and the
    // upload waits for the next unrelated flush (digest, rework round 2).
    _notifyCaptured();
    if (fromPath != null) {
      await eng.enqueueDelete(sc, identity!, fromPath, removeLocal: false);
    }
    return null;
  }

  Future<void> _enqueueOrMark(
    DriveEngineApi eng,
    DriveMountScope sc,
    DrivePath path,
    Uint8List bytes,
  ) async {
    if (bytes.length > eng.provider.capabilities.maxFileBytes) {
      await eng.markTooLarge(sc, identity!, path, bytes.length);
      return;
    }
    await eng.enqueueUpload(sc, identity!, path, bytes, writeLocal: false);
  }

  /// gh-2618 review (write capture): the exclusive-create seam is a write
  /// like any other — the created (empty) file is captured as an upload so
  /// it reaches the user's other devices. The one in-repo caller is the
  /// CLI manifest lock (outside the sessions mount), which stays a pure
  /// passthrough via [_inMount]; anything created INSIDE the mount syncs.
  @override
  Future<Result<void, FileError>> createFileExclusive(String path) async {
    final result = await switch (delegate) {
      final ExclusiveCreateFileSystem exclusive =>
        exclusive.createFileExclusive(mapPath(path)),
      _ => Future<Result<void, FileError>>.value(
        Err(
          FileError(
            FileErrorCode.notSupported,
            'createFileExclusive not supported by $delegate',
            path: path,
          ),
        ),
      ),
    };
    if (!result.isOk) return result;
    if (_drivePath(path) == null) return result;
    return _captureWrite(path, () async => result);
  }

  /// Directories are created but NOT captured: the platform namespace has
  /// no folder items — a folder exists implicitly once its first file
  /// lands (ticket wording: "createDir → provider folder item **or
  /// implicit**"). Documented decision (gh-2618 review), not an omission:
  /// the listing still shows the folder locally, and the first file
  /// written inside it syncs the whole path chain.
  @override
  Future<Result<void, FileError>> createDir(
    String path, {
    bool recursive = true,
  }) => delegate.createDir(mapPath(path), recursive: recursive);
}
