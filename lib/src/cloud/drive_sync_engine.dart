import '../runtime/drive_engine_client.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../env/execution_env.dart';
import '../product/fa_product_config.dart';
import 'cloud_session_synchronizer.dart';
import 'drive_contract.dart';
import 'drive_sync_store.dart';

part 'drive_sync_auto_resolver.dart';

typedef _FlushConflictResolution = ({
  DriveWorkspaceSnapshot snapshot,
  bool retry,
});

typedef _RetryResolution = ({DriveWorkspaceSnapshot snapshot, bool resolved});

typedef DriveUtcNow = DateTime Function();
typedef DriveOperationId = String Function();

/// Deferred sandbox mutation a pull applies AFTER the store CAS save:
/// `bytes` null → remove the sandbox bytes, non-null → write them.
typedef DrivePullMutation = ({DrivePath path, Uint8List? bytes});

/// Per-remote-item pull outcome: `state` null → drop the snapshot entry.
typedef DrivePullUpdate = ({
  String key,
  DriveFileState? state,
  DrivePullMutation? mutation,
});

/// A dirty path raced a remote revision change — an explicit conflict.
typedef DrivePullRaceConflict = ({String key, DriveFileState state});

/// Outcome of recording a remote deletion on one entry.
typedef DrivePullDeleteOutcome = ({DriveFileState state, Uint8List? bytes});

/// Outcome of downloading one remote entry.
typedef DrivePullDownloadOutcome = ({DriveFileState state, Uint8List bytes});

/// Conditional-revision drive synchronizer. It deliberately knows nothing
/// about a specific cloud provider or product and is never constructed for
/// stock Fa unless a host explicitly registers a provider.
final class DriveSyncEngine implements DriveEngineApi {
  DriveSyncEngine({
    required this.provider,
    required this.store,
    required this.env,
    this.mode = DriveSyncMode.eager,
    this.autoResolve = false,
    DriveUtcNow? now,
    DriveOperationId? operationId,
  }) : now = now ?? (() => DateTime.now().toUtc()),
       operationId = operationId ?? _defaultOperationId;

  @override
  final DriveSyncProvider provider;
  @override
  final DriveSyncStore store;
  final ExecutionEnv env;

  /// gh-2618: [DriveSyncMode.eager] (the default) keeps the historical
  /// byte-identical behaviour; [DriveSyncMode.lazy] records placeholders and
  /// downloads only through [hydrate].
  final DriveSyncMode mode;

  /// Product opt-in. False retains durable manual conflicts and the explicit
  /// keep-local/accept-remote APIs; true resolves them inside the FIFO flush.
  @override
  final bool autoResolve;

  /// Single-flight guards for [hydrate] keyed by mount + collision key (E7).
  final _inFlight = <String, Future<DriveWorkspaceSnapshot>>{};
  final DriveUtcNow now;
  final DriveOperationId operationId;

  /// Store mutex: snapshot load/merge/CAS-save only, never held across
  /// network I/O, so a sandbox write waits at most for another store access.
  Future<void> _storeTail = Future<void>.value();

  /// Flush/pull lane: orders flush, pull and conflict resolution as the old
  /// single queue did, without holding the store mutex across network calls.
  /// Hydration and outbox capture never enter this lane.
  Future<void> _syncLaneTail = Future<void>.value();

  /// Flush/pull operations running or waiting on [_syncLaneTail].
  int _laneOperations = 0;

  /// Whether a flush or pull is running or waiting. Sandbox capture uses
  /// this only as a hint; capture itself never waits on the network.
  bool get hasSerializedBacklog => _laneOperations > 0;

  /// Listeners notified after every successful snapshot save made through
  /// this engine (metadata caches invalidate on it).
  final _snapshotListeners = <void Function(String scopeKey)>{};

  @override
  void addSnapshotListener(void Function(String scopeKey) listener) =>
      _snapshotListeners.add(listener);

  @override
  void removeSnapshotListener(void Function(String scopeKey) listener) =>
      _snapshotListeners.remove(listener);

  /// Drops metadata caches after the snapshot store was written or observed
  /// outside this engine's own saves (a host refresh that reloaded the
  /// store, another tab's IndexedDB write seen by a pull).
  @override
  void notifySnapshotChanged(String scopeKey) => _notifySnapshotSaved(scopeKey);

  void _notifySnapshotSaved(String scopeKey) {
    for (final listener in [..._snapshotListeners]) {
      listener(scopeKey);
    }
  }

  /// Per-path local sandbox mutation count since engine start. A pull skips
  /// its sandbox byte write when the generation moved during its network phase.
  final _localMutationGeneration = <String, int>{};

  /// Records that the local sandbox bytes of [path] (drive namespace) just
  /// changed on this device.
  @override
  void noteLocalMutation(DrivePath path) {
    final key = path.absolute;
    _localMutationGeneration[key] = (_localMutationGeneration[key] ?? 0) + 1;
  }

  int _generationOf(String key) => _localMutationGeneration[key] ?? 0;

  static Future<T> _chain<T>(
    Future<void> Function(Future<void> next) setTail,
    Future<void> tail,
    Future<T> Function() action,
  ) {
    final completer = Completer<T>();
    final next = tail.then((_) async {
      try {
        completer.complete(await action());
      } on Object catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    setTail(next);
    return completer.future;
  }

  /// Runs [action] while holding the short store mutex.
  Future<T> _withStoreLock<T>(Future<T> Function() action) =>
      _chain<T>((next) => _storeTail = next, _storeTail, action);

  Future<T> _withSyncLane<T>(Future<T> Function() action) {
    _laneOperations++;
    return _chain<T>(
      (next) => _syncLaneTail = next,
      _syncLaneTail,
      action,
    ).whenComplete(() {
      _laneOperations--;
    });
  }

  /// Loads a snapshot under the store mutex.
  Future<DriveWorkspaceSnapshot> _loadLocked(String scopeKey) =>
      _withStoreLock(() => store.load(scopeKey));

  /// Saves [desired] (derived from [base]) under the store mutex. If another
  /// writer saved since [base] was loaded, the change is rebased onto the
  /// latest snapshot instead of failing or overwriting that writer.
  Future<DriveWorkspaceSnapshot> _commitDerived(
    DriveWorkspaceSnapshot base,
    DriveWorkspaceSnapshot desired,
  ) => _withStoreLock(() => _commitDerivedLocked(base, desired));

  Future<DriveWorkspaceSnapshot> _commitDerivedLocked(
    DriveWorkspaceSnapshot base,
    DriveWorkspaceSnapshot desired,
  ) async {
    for (var attempt = 0; ; attempt++) {
      final latest = await store.load(base.scopeKey);
      final next = latest.storageRevision == base.storageRevision
          ? desired
          : _rebaseSnapshot(base, desired, latest);
      try {
        final saved = await store.save(
          next,
          expectedStorageRevision: latest.storageRevision,
        );
        _notifySnapshotSaved(base.scopeKey);
        return saved;
      } on DriveStoreConcurrencyException {
        if (attempt >= 5) rethrow;
      }
    }
  }

  static bool _sameFile(DriveFileState? a, DriveFileState? b) {
    if (a == null || b == null) return a == null && b == null;
    if (identical(a, b)) return true;
    return jsonEncode(a.toJson()) == jsonEncode(b.toJson());
  }

  static bool _sameOperation(DriveOperationRecord a, DriveOperationRecord b) =>
      a.operationId == b.operationId &&
      a.localRevision == b.localRevision &&
      a.sha256 == b.sha256 &&
      a.baseRevision == b.baseRevision &&
      a.delete == b.delete &&
      a.bytes.length == b.bytes.length;

  /// Three-way merge of a snapshot change. Rows/operations the operation did
  /// not change keep the latest value. When both sides changed the same path,
  /// a newer local edit in [latest] wins for local fields, the operation's
  /// remote metadata is carried over, and a landed hydration is never reverted.
  static DriveWorkspaceSnapshot _rebaseSnapshot(
    DriveWorkspaceSnapshot base,
    DriveWorkspaceSnapshot desired,
    DriveWorkspaceSnapshot latest,
  ) {
    final files = _rebaseFiles(base, desired, latest);
    final pending = _rebasePending(base, desired, latest);
    final cursor = desired.cursor != base.cursor && latest.cursor == base.cursor
        ? desired.cursor
        : latest.cursor;
    return latest.copyWith(
      files: files,
      pending: pending,
      cursor: cursor,
      nextLocalRevision: desired.nextLocalRevision > latest.nextLocalRevision
          ? desired.nextLocalRevision
          : latest.nextLocalRevision,
    );
  }

  static Map<String, DriveFileState> _rebaseFiles(
    DriveWorkspaceSnapshot base,
    DriveWorkspaceSnapshot desired,
    DriveWorkspaceSnapshot latest,
  ) {
    final files = {...latest.files};
    final keys = {...base.files.keys, ...desired.files.keys};
    for (final key in keys) {
      final b = base.files[key];
      final d = desired.files[key];
      final l = latest.files[key];
      if (_sameFile(b, d)) continue;
      if (_sameFile(l, b)) {
        if (d == null) {
          files.remove(key);
        } else {
          files[key] = d;
        }
        continue;
      }
      if (d == null || l == null) continue; // latest removal/insert wins
      files[key] = _rebaseConflictedFile(latest, key, b, d, l);
    }

    return files;
  }

  /// Rebases one path whose operation changed it and whose latest value
  /// diverged from [b] as well (both sides changed the same path).
  static DriveFileState _rebaseConflictedFile(
    DriveWorkspaceSnapshot latest,
    String key,
    DriveFileState? b,
    DriveFileState d,
    DriveFileState l,
  ) {
    final latestPending = latest.pending.any((op) => op.path.absolute == key);
    final latestLocalNewer =
        l.localRevision > (b?.localRevision ?? 0) || l.dirty || latestPending;
    if (latestLocalNewer) {
      final remoteMoved =
          d.remoteRevision != (b?.remoteRevision ?? l.remoteRevision);
      return l.copyWith(
        remoteRevision: d.remoteRevision,
        remoteSha256: d.remoteSha256,
        remoteSize: d.remoteSize,
        status: remoteMoved && d.remoteRevision != l.remoteRevision
            ? DriveSyncStatus.conflict
            : l.status,
        dirty: true,
      );
    }
    if (l.contentLocal &&
        !d.contentLocal &&
        l.remoteRevision == d.remoteRevision) {
      return l;
    }
    return d.copyWith(
      localRevision: l.localRevision > d.localRevision
          ? l.localRevision
          : d.localRevision,
    );
  }

  static List<DriveOperationRecord> _rebasePending(
    DriveWorkspaceSnapshot base,
    DriveWorkspaceSnapshot desired,
    DriveWorkspaceSnapshot latest,
  ) {
    final pending = [...latest.pending];
    final baseById = {for (final op in base.pending) op.operationId: op};
    final desiredById = {for (final op in desired.pending) op.operationId: op};
    for (final entry in baseById.entries) {
      final d = desiredById[entry.key];
      final index = pending.indexWhere((op) => op.operationId == entry.key);
      if (index < 0) continue;
      final current = pending[index];
      if (!_sameOperation(current, entry.value)) continue; // newer coalesced
      if (d == null) {
        pending.removeAt(index);
      } else if (!_sameOperation(d, entry.value)) {
        pending[index] = d;
      }
    }
    for (final op in desired.pending) {
      if (baseById.containsKey(op.operationId)) continue;
      if (pending.any((other) => other.operationId == op.operationId)) {
        continue;
      }
      pending.add(op);
    }
    // Keep the desired FIFO order for operations it still carries.
    final order = {
      for (var i = 0; i < desired.pending.length; i++)
        desired.pending[i].operationId: i,
    };
    pending.sort((a, b) {
      final ia = order[a.operationId];
      final ib = order[b.operationId];
      if (ia == null || ib == null) return 0;
      return ia.compareTo(ib);
    });

    return pending;
  }

  @override
  Future<DriveWorkspaceSnapshot> enqueueUpload(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
    Uint8List bytes, {
    bool writeLocal = true,
  }) => _withStoreLock(
    () => _enqueueUpload(scope, identity, path, bytes, writeLocal: writeLocal),
  );

  Future<DriveWorkspaceSnapshot> _enqueueUpload(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
    Uint8List bytes, {
    required bool writeLocal,
  }) async {
    _checkIdentity(scope, identity);
    provider.capabilities.requireUpload(bytes.length);
    var snapshot = await store.load(scope.mountKey);
    _checkCollision(snapshot, path);
    final revision = snapshot.nextLocalRevision;
    final previous = snapshot.files[path.absolute];
    // gh-2631 R5.2: an append storm must not enqueue N full-content
    // operations. A second pending UPLOAD for the same path replaces the last
    // one (same never-sent idempotency key, latest bytes/sha/revision).
    final pending = [...snapshot.pending];
    // gh-2631 review (PRRT_…DtS2): coalescing must never cross a pending
    // delete (replay would tombstone the re-created file), so search only
    // the segment after the last same-path pending delete.
    final lastDelete = pending.lastIndexWhere(
      (candidate) =>
          candidate.delete && candidate.path.absolute == path.absolute,
    );
    final searchFrom = lastDelete + 1;
    var coalesceAt = -1;
    for (var i = pending.length - 1; i >= searchFrom; i--) {
      final candidate = pending[i];
      if (!candidate.delete && candidate.path.absolute == path.absolute) {
        coalesceAt = i;
        break;
      }
    }
    final appendOffset = await _appendSuffixOffset(path, bytes, previous);
    final fullSha = await cryptoSha256Async(bytes);
    final operation = appendOffset == null
        ? _newOperation(
            scope: scope,
            path: path,
            bytes: bytes,
            sha256: fullSha,
            baseRevision: previous?.remoteRevision,
            localRevision: revision,
            authGeneration: identity.authGeneration,
            operationId: coalesceAt >= 0
                ? pending[coalesceAt].operationId
                : null,
          )
        : _newAppendOperation(
            scope: scope,
            path: path,
            fullBytes: bytes,
            fullSha256: fullSha,
            suffixOffset: appendOffset,
            baseRevision: previous?.remoteRevision,
            localRevision: revision,
            authGeneration: identity.authGeneration,
            operationId: coalesceAt >= 0
                ? pending[coalesceAt].operationId
                : null,
          );
    if (coalesceAt >= 0) {
      pending[coalesceAt] = operation;
    } else {
      pending.add(operation);
    }
    final files = {...snapshot.files};
    files[path.absolute] = DriveFileState(
      collisionKey: path.collisionKey,
      localRevision: revision,
      localSha256: operation.sha256,
      remoteRevision: previous?.remoteRevision,
      remoteSha256: previous?.remoteSha256,
      remoteSize: previous?.remoteSize,
      status: DriveSyncStatus.syncing,
      dirty: true,
      contentLocal: true,
      size: bytes.length,
      lastHydratedAt: now(),
    );
    snapshot = await _commitDerivedLocked(
      snapshot,
      snapshot.copyWith(
        nextLocalRevision: revision + 1,
        files: files,
        pending: pending,
      ),
    );
    if (writeLocal) await _writeLocal(path, bytes);
    return snapshot;
  }

  @override
  Future<DriveWorkspaceSnapshot> enqueueDelete(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path, {
    bool removeLocal = true,
  }) => _withStoreLock(
    () => _enqueueDelete(scope, identity, path, removeLocal: removeLocal),
  );

  Future<DriveWorkspaceSnapshot> _enqueueDelete(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path, {
    required bool removeLocal,
  }) async {
    _checkIdentity(scope, identity);
    var snapshot = await store.load(scope.mountKey);
    final revision = snapshot.nextLocalRevision;
    final previous = snapshot.files[path.absolute];
    final operation = _newOperation(
      scope: scope,
      path: path,
      bytes: Uint8List(0),
      baseRevision: previous?.remoteRevision,
      localRevision: revision,
      authGeneration: identity.authGeneration,
      delete: true,
    );
    final files = {...snapshot.files};
    files[path.absolute] = DriveFileState(
      collisionKey: path.collisionKey,
      localRevision: revision,
      localSha256: operation.sha256,
      remoteRevision: previous?.remoteRevision,
      remoteSha256: previous?.remoteSha256,
      status: DriveSyncStatus.syncing,
      dirty: true,
    );
    snapshot = await _commitDerivedLocked(
      snapshot,
      snapshot.copyWith(
        nextLocalRevision: revision + 1,
        files: files,
        pending: [...snapshot.pending, operation],
      ),
    );
    if (removeLocal) {
      (await env.remove(path.absolute, force: true)).getOrThrow();
    }
    return snapshot;
  }

  /// gh-2618 write capture: records a file above the provider size cap as
  /// `tooLargeForDrive` — local content, never uploaded, never deleted (AC6).
  /// The visible badge state survives flush/pull because the entry is not
  /// dirty and not pending.
  @override
  Future<DriveWorkspaceSnapshot> markTooLarge(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
    int size,
  ) => _withStoreLock(() => _markTooLarge(scope, identity, path, size));

  Future<DriveWorkspaceSnapshot> _markTooLarge(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
    int size,
  ) async {
    _checkIdentity(scope, identity);
    final snapshot = await store.load(scope.mountKey);
    final previous = snapshot.files[path.absolute];
    final files = {...snapshot.files};
    files[path.absolute] = DriveFileState(
      collisionKey: path.collisionKey,
      localRevision: previous?.localRevision ?? 0,
      localSha256: previous?.localSha256,
      remoteRevision: previous?.remoteRevision,
      remoteSha256: previous?.remoteSha256,
      status: DriveSyncStatus.tooLargeForDrive,
      dirty: false,
      contentLocal: true,
      size: size,
      lastHydratedAt: now(),
      lastSyncedAt: previous?.lastSyncedAt,
    );
    return await _commitDerivedLocked(
      snapshot,
      snapshot.copyWith(files: files),
    );
  }

  /// gh-2618 AC8/E5: re-fences queued operations after a same-account
  /// re-authentication (sign-out → sign-in advances the auth fence). The
  /// store is namespaced by tenant+subject, so another account never sees it.
  @override
  Future<DriveWorkspaceSnapshot> refencePending(
    DriveMountScope scope,
    CloudIdentity identity,
  ) => _withStoreLock(() => _refencePending(scope, identity));

  Future<DriveWorkspaceSnapshot> _refencePending(
    DriveMountScope scope,
    CloudIdentity identity,
  ) async {
    _checkIdentity(scope, identity);
    final snapshot = await store.load(scope.mountKey);
    if (snapshot.pending.isEmpty) return snapshot;
    final pending = [
      for (final operation in snapshot.pending)
        operation.refence(identity.authGeneration),
    ];
    return await _commitDerivedLocked(
      snapshot,
      snapshot.copyWith(pending: pending),
    );
  }

  /// Flushes pending operations FIFO. Every remote attempt uses the durable
  /// operation id; a crash after remote success but before local CAS replays
  /// the same key and never creates a duplicate mutation.
  @override
  Future<DriveWorkspaceSnapshot> flush(
    DriveMountScope scope,
    CloudIdentity identity, {
    bool respectRetryAt = false,
  }) => _flushSingleFlight(scope, identity, respectRetryAt: respectRetryAt);

  /// In-flight flush per mount. A concurrent [flush] joins it instead of
  /// sending the same head operation twice; if the joined call asked for a
  /// stricter pass (respectRetryAt=false) or arrived after the running pass
  /// started, one follow-up pass runs after it.
  final _flushInFlight = <String, Future<DriveWorkspaceSnapshot>>{};
  final _flushRerun = <String, bool>{};

  Future<DriveWorkspaceSnapshot> _flushSingleFlight(
    DriveMountScope scope,
    CloudIdentity identity, {
    required bool respectRetryAt,
  }) {
    final key = scope.mountKey;
    final running = _flushInFlight[key];
    if (running != null) {
      if (!respectRetryAt) _flushRerun[key] = true;
      return running;
    }
    late final Future<DriveWorkspaceSnapshot> future;
    future =
        _withSyncLane(
              () => _flush(scope, identity, respectRetryAt: respectRetryAt),
            )
            .then((snapshot) async {
              if (_flushRerun.remove(key) ?? false) {
                if (identical(_flushInFlight[key], future)) {
                  _flushInFlight.remove(key);
                }
                return flush(scope, identity, respectRetryAt: respectRetryAt);
              }
              return snapshot;
            })
            .whenComplete(() {
              if (identical(_flushInFlight[key], future)) {
                _flushInFlight.remove(key);
              }
            });
    _flushInFlight[key] = future;
    return future;
  }

  static bool _isPausedForRetry(DriveFileState? file, DateTime currentTime) {
    final retryAt = file?.retryAt;
    return retryAt != null && retryAt.isAfter(currentTime);
  }

  /// Picks the next eligible pending operation. When [respectRetryAt] is true,
  /// backed-off paths (e.g. 402 quotaExceeded or 409 upload_in_progress) are
  /// skipped without starving unrelated paths, while preserving FIFO order
  /// for operations on the same path.
  int _nextFlushableIndex(
    DriveWorkspaceSnapshot snapshot, {
    required bool respectRetryAt,
    required Set<String> attemptedPaths,
  }) {
    if (!respectRetryAt) return snapshot.pending.isEmpty ? -1 : 0;
    final currentTime = now();
    final blockedPaths = <String>{...attemptedPaths};
    for (var i = 0; i < snapshot.pending.length; i++) {
      final op = snapshot.pending[i];
      final key = op.path.absolute;
      if (blockedPaths.contains(key)) continue;
      final file = snapshot.files[key];
      if (_isPausedForRetry(file, currentTime)) {
        blockedPaths.add(key);
        continue;
      }
      if (file?.status == DriveSyncStatus.conflict && !autoResolve) {
        blockedPaths.add(key);
        continue;
      }
      return i;
    }
    return -1;
  }

  Future<DriveWorkspaceSnapshot> _flush(
    DriveMountScope scope,
    CloudIdentity identity, {
    bool respectRetryAt = false,
  }) async {
    _checkIdentity(scope, identity);
    var snapshot = await store.load(scope.mountKey);
    // Production wiring flushes BEFORE the initial pull. Restore any stale
    // sandbox copy from the durable outbox before an upload can clear the
    // pending operation (and before the open session projects that copy).
    await _repairPendingUploads(snapshot);
    final attemptedFailedPaths = <String>{};
    var processed = 0;
    while (snapshot.pending.isNotEmpty) {
      final opIndex = _nextFlushableIndex(
        snapshot,
        respectRetryAt: respectRetryAt,
        attemptedPaths: attemptedFailedPaths,
      );
      if (opIndex < 0) return snapshot;
      final operation = snapshot.pending[opIndex];
      if (operation.authGeneration != identity.authGeneration) {
        throw const DriveProviderException(
          DriveErrorKind.providerReauthRequired,
          'pending operation belongs to a fenced auth generation',
        );
      }
      final file = snapshot.files[operation.path.absolute];
      final pre = await _flushPrecheck(
        scope,
        identity,
        snapshot,
        operation,
        file,
        opIndex: opIndex,
        respectRetryAt: respectRetryAt,
        attemptedFailedPaths: attemptedFailedPaths,
      );
      if (pre != null) {
        if (pre.stop) return pre.snapshot;
        snapshot = pre.snapshot;
        continue;
      }
      final baseRevision = file?.remoteRevision ?? operation.baseRevision;
      var result = await _sendPendingOperation(
        scope: scope,
        identity: identity,
        operation: operation,
        file: file,
        baseRevision: baseRevision,
      );
      // Deleting an already-absent remote item is the desired end state; a
      // parked op would block every later upload in the FIFO outbox forever.
      result = _normalizeAbsentDeleteResult(result, operation, baseRevision);
      if (!result.isOk) {
        final failed = await _flushFailureStep(
          scope,
          identity,
          snapshot,
          operation,
          baseRevision,
          result.error!,
          opIndex: opIndex,
          respectRetryAt: respectRetryAt,
          attemptedFailedPaths: attemptedFailedPaths,
        );
        if (failed.stop) return failed.snapshot;
        snapshot = failed.snapshot;
        continue;
      }

      snapshot = await _applyFlushSuccess(
        scope: scope,
        snapshot: snapshot,
        operation: operation,
        remote: result.value!,
      );
      if (++processed % 16 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    return snapshot;
  }

  /// Conflict / identical-content checks before sending [operation].
  /// Returns null when the operation should be sent; otherwise the next
  /// snapshot and whether the flush pass must stop.
  Future<({DriveWorkspaceSnapshot snapshot, bool stop})?> _flushPrecheck(
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    DriveFileState? file, {
    required int opIndex,
    required bool respectRetryAt,
    required Set<String> attemptedFailedPaths,
  }) async {
    if (opIndex == 0) {
      final conflict = await _resolveFlushConflict(
        scope,
        identity,
        snapshot,
        file,
      );
      if (conflict != null) {
        if (conflict.retry) {
          return (snapshot: conflict.snapshot, stop: false);
        }
        if (!respectRetryAt) return (snapshot: conflict.snapshot, stop: true);
        attemptedFailedPaths.add(operation.path.absolute);
        return (snapshot: conflict.snapshot, stop: false);
      }
    } else if (file?.status == DriveSyncStatus.conflict) {
      attemptedFailedPaths.add(operation.path.absolute);
      return (snapshot: snapshot, stop: false);
    }
    final identical = await _completeIdenticalFlush(snapshot, operation, file);
    if (identical != null) return (snapshot: identical, stop: false);
    return null;
  }

  /// Handles a failed send of [operation]: precondition retry, failure
  /// recording, and whether a backed-off pass may continue.
  Future<({DriveWorkspaceSnapshot snapshot, bool stop})> _flushFailureStep(
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    String? baseRevision,
    DriveProviderException error, {
    required int opIndex,
    required bool respectRetryAt,
    required Set<String> attemptedFailedPaths,
  }) async {
    if (opIndex == 0) {
      final retry = await _retryPreconditionFlush(
        scope,
        identity,
        snapshot,
        error,
      );
      if (retry != null) {
        if (retry.resolved) return (snapshot: retry.snapshot, stop: false);
        if (!respectRetryAt) return (snapshot: retry.snapshot, stop: true);
        attemptedFailedPaths.add(operation.path.absolute);
        return (snapshot: retry.snapshot, stop: false);
      }
    }
    final recorded = await _recordFlushFailure(
      scope,
      snapshot,
      operation,
      baseRevision,
      error,
    );
    if (!respectRetryAt) return (snapshot: recorded, stop: true);
    final updatedFile = recorded.files[operation.path.absolute];
    if (!_isPausedForRetry(updatedFile, now())) {
      return (snapshot: recorded, stop: true);
    }
    attemptedFailedPaths.add(operation.path.absolute);
    return (snapshot: recorded, stop: false);
  }

  Future<_FlushConflictResolution?> _resolveFlushConflict(
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
    DriveFileState? file,
  ) async {
    if (file?.status != DriveSyncStatus.conflict) return null;
    if (!autoResolve) return (snapshot: snapshot, retry: false);
    final resolution = await _autoResolveHead(scope, identity, snapshot);
    return (snapshot: resolution.snapshot, retry: resolution.resolved);
  }

  Future<DriveWorkspaceSnapshot?> _completeIdenticalFlush(
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    DriveFileState? file,
  ) async {
    // Re-saving identical bytes is a no-op, not a new Drive revision.
    if (!autoResolve ||
        operation.delete ||
        file?.remoteRevision != operation.baseRevision ||
        file?.remoteSha256 != operation.sha256) {
      return null;
    }
    return _autoCompleteWithoutRevision(
      snapshot,
      operation,
      RemoteDriveItem(
        path: operation.path,
        revision: operation.baseRevision,
        sha256: operation.sha256,
        // A suffix operation stores only the tail — the remote size is the
        // full file's (the remote already holds the identical full content).
        size:
            file?.remoteSize ??
            (operation.appendOffset ?? 0) + operation.bytes.length,
        modifiedAt: now(),
      ),
      resolution: 'identical content already on Drive',
    );
  }

  DriveResult<RemoteDriveItem> _normalizeAbsentDeleteResult(
    DriveResult<RemoteDriveItem> result,
    DriveOperationRecord operation,
    String? baseRevision,
  ) {
    // Deleting an already-absent remote item is the desired end state; a
    // parked op would block every later upload in the FIFO outbox forever.
    if (result.isOk ||
        !operation.delete ||
        result.error!.kind != DriveErrorKind.notFound) {
      return result;
    }
    return DriveResult.ok(
      RemoteDriveItem(
        path: operation.path,
        revision: baseRevision,
        sha256: null,
        size: 0,
        modifiedAt: now(),
        deleted: true,
      ),
    );
  }

  Future<_RetryResolution?> _retryPreconditionFlush(
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
    DriveProviderException error,
  ) async {
    if (!autoResolve || error.kind != DriveErrorKind.preconditionFailed) {
      return null;
    }
    final resolution = await _autoResolveHead(scope, identity, snapshot);
    return (snapshot: resolution.snapshot, resolved: resolution.resolved);
  }

  Future<DriveResult<RemoteDriveItem>> _sendPendingOperation({
    required DriveMountScope scope,
    required CloudIdentity identity,
    required DriveOperationRecord operation,
    required DriveFileState? file,
    required String? baseRevision,
  }) async {
    if (operation.delete) {
      return provider.delete(
        DriveDeleteRequest(
          scope: scope,
          path: operation.path,
          operationId: operation.operationId,
          baseRevision: baseRevision,
          authGeneration: identity.authGeneration,
        ),
      );
    }
    return _uploadPendingFile(
      scope: scope,
      identity: identity,
      operation: operation,
      file: file,
      baseRevision: baseRevision,
    );
  }

  static bool _isSessionLog(DrivePath path) {
    final segments = path.segments;
    return segments.length >= 2 &&
        segments[segments.length - 2] == 'sessions' &&
        segments.last.endsWith('.jsonl');
  }

  Future<DriveResult<RemoteDriveItem>> _uploadPendingFile({
    required DriveMountScope scope,
    required CloudIdentity identity,
    required DriveOperationRecord operation,
    required DriveFileState? file,
    required String? baseRevision,
  }) async {
    final appendProvider = provider is DriveAppendProvider
        ? provider as DriveAppendProvider
        : null;
    final parsedBase = _driveRevisionNumber(baseRevision);
    // Suffix operation (captured append-only session log): the payload is
    // ONLY the appended tail, verified against the remote base at capture
    // time — send it straight through the append API, never the whole file.
    if (operation.appendOffset != null) {
      return _uploadSuffixOperation(
        scope: scope,
        identity: identity,
        operation: operation,
        baseRevision: baseRevision,
        parsedBase: parsedBase,
        appendProvider: appendProvider,
      );
    }
    if (_isShorterSessionLog(operation, file)) {
      return DriveResult.failure(
        const DriveProviderException(
          DriveErrorKind.preconditionFailed,
          'local session log is shorter than the remote revision',
        ),
      );
    }
    final appended = await _appendTailIfPossible(
      scope: scope,
      identity: identity,
      operation: operation,
      file: file,
      parsedBase: parsedBase,
      appendProvider: appendProvider,
    );
    var fallbackOpId = operation.operationId;
    if (appended != null) {
      if (appended.isOk) return appended;
      if (!_shouldFallbackFromAppendFailure(appended.error)) return appended;
      // The /append attempt already used operation.operationId with a suffix
      // fingerprint; mint a fresh operationId for the whole-file upload so
      // the server never rejects it with 409 operation_id_conflict.
      fallbackOpId = operationId();
    }
    return _uploadWholeOperation(
      scope: scope,
      identity: identity,
      operation: operation,
      bytes: operation.bytes,
      baseRevision: baseRevision,
      operationIdOverride: fallbackOpId,
    );
  }

  Future<DriveResult<RemoteDriveItem>> _uploadSuffixOperation({
    required DriveMountScope scope,
    required CloudIdentity identity,
    required DriveOperationRecord operation,
    required String? baseRevision,
    required int? parsedBase,
    required DriveAppendProvider? appendProvider,
  }) async {
    if (appendProvider != null && parsedBase != null) {
      final appended = await appendProvider.append(
        DriveAppendRequest(
          scope: scope,
          path: operation.path,
          bytes: operation.bytes,
          baseRevision: parsedBase,
          operationId: operation.operationId,
          authGeneration: identity.authGeneration,
        ),
      );
      // A provider that ignores operation_id (older platform) can COMMIT
      // the suffix and lose the response — the retry then meets a stale
      // base_revision 409. Reconciled by size, then by content hash.
      if (appended.isOk) return appended;
      if (appended.error?.kind == DriveErrorKind.preconditionFailed &&
          await _appendAlreadyCommitted(scope, operation)) {
        return provider.get(scope, operation.path);
      }
      // Do not fall back to reading, hashing, and re-uploading a multi-MB
      // file when the server rejected the append for quota/plan/auth/transient
      // (402 quota_exceeded, 409 upload_in_progress, 429 rate_limited).
      if (!_shouldFallbackFromAppendFailure(appended.error)) {
        return appended;
      }
    }
    // Fallback: the full local content is still on disk (same sha) —
    // upload it whole so an append-less provider or a lost append still
    // converges.
    final full = await _localFullBytesFor(operation);
    if (full != null) {
      return _uploadWholeOperation(
        scope: scope,
        identity: identity,
        operation: operation,
        bytes: full,
        baseRevision: baseRevision,
        // Fresh operationId when falling back from /append to full upload.
        operationIdOverride: operationId(),
      );
    }
    return DriveResult.failure(
      const DriveProviderException(
        DriveErrorKind.preconditionFailed,
        'append-only pending operation — local bytes no longer match',
      ),
    );
  }

  static bool _isOperationIdConflict(DriveProviderException? error) {
    if (error == null) return false;
    final msg = error.message.toLowerCase();
    return msg.contains('operation_id_conflict') ||
        msg.contains('operation_id was already used');
  }

  static bool _shouldFallbackFromAppendFailure(DriveProviderException? error) {
    if (error == null) return true;
    if (error.kind == DriveErrorKind.transient && error.statusCode == 409) {
      return false;
    }
    return switch (error.kind) {
      DriveErrorKind.quotaExceeded ||
      DriveErrorKind.inactivePlan ||
      DriveErrorKind.providerReauthRequired ||
      DriveErrorKind.tooLarge ||
      DriveErrorKind.rateLimited => false,
      _ => true,
    };
  }

  Future<DriveResult<RemoteDriveItem>> _uploadWholeOperation({
    required DriveMountScope scope,
    required CloudIdentity identity,
    required DriveOperationRecord operation,
    required Uint8List bytes,
    required String? baseRevision,
    String? operationIdOverride,
  }) => provider.upload(
    DriveUploadRequest(
      scope: scope,
      path: operation.path,
      bytes: bytes,
      sha256: operation.sha256,
      operationId: operationIdOverride ?? operation.operationId,
      baseRevision: baseRevision,
      authGeneration: identity.authGeneration,
    ),
  );

  static bool _isShorterSessionLog(
    DriveOperationRecord operation,
    DriveFileState? file,
  ) {
    if (!_isSessionLog(operation.path)) return false;
    final remoteSize = file?.remoteSize;
    final remoteSha = file?.remoteSha256;
    if (remoteSize == null || remoteSize <= 0 || remoteSha == null) {
      return false;
    }
    return operation.bytes.length < remoteSize && operation.sha256 != remoteSha;
  }

  static bool _canAppendTail(
    DriveAppendProvider? appendProvider,
    int? parsedBase,
    int? remoteSize,
    String? remoteSha,
  ) =>
      appendProvider != null &&
      parsedBase != null &&
      remoteSize != null &&
      remoteSize > 0 &&
      remoteSha != null;

  Future<DriveResult<RemoteDriveItem>?> _appendTailIfPossible({
    required DriveMountScope scope,
    required CloudIdentity identity,
    required DriveOperationRecord operation,
    required DriveFileState? file,
    required int? parsedBase,
    required DriveAppendProvider? appendProvider,
  }) async {
    final remoteSize = file?.remoteSize;
    final remoteSha = file?.remoteSha256;
    if (!_canAppendTail(appendProvider, parsedBase, remoteSize, remoteSha)) {
      return null;
    }
    if (operation.bytes.length <= remoteSize!) return null;
    // Prefix of a multi-MB session log: hash it in yielding chunks so the
    // web main thread (shared with voice capture) is not blocked.
    if (await cryptoSha256Async(
          Uint8List.sublistView(operation.bytes, 0, remoteSize),
        ) !=
        remoteSha) {
      return null;
    }
    return appendProvider!.append(
      DriveAppendRequest(
        scope: scope,
        path: operation.path,
        bytes: Uint8List.sublistView(operation.bytes, remoteSize),
        baseRevision: parsedBase!,
        operationId: operation.operationId,
        authGeneration: identity.authGeneration,
      ),
    );
  }

  /// True when the remote file already holds the operation's whole local
  /// content — a suffix append that committed but whose response was lost.
  /// Size equality is only a cheap pre-filter: another client may have
  /// appended a DIFFERENT suffix of equal length, so the remote bytes are
  /// downloaded and hashed against the full local content hash.
  Future<bool> _appendAlreadyCommitted(
    DriveMountScope scope,
    DriveOperationRecord operation,
  ) async {
    final remote = await provider.get(scope, operation.path);
    final item = remote.valueOrNull;
    if (!remote.isOk || item == null) return false;
    final expected = (operation.appendOffset ?? 0) + operation.bytes.length;
    if (item.size != expected) return false;
    final match = await _remoteHoldsFullContent(scope, operation);
    print(
      '[fah][drive] append 409 reconcile ${operation.path.absolute}: '
      'remoteSize=${item.size} expectedSize=$expected '
      'contentMatch=${match ?? 'unknown'}',
    );
    return match ?? false;
  }

  /// Whether the remote bytes hash to [DriveOperationRecord.sha256] (the
  /// full post-append local content). Null when the download failed.
  Future<bool?> _remoteHoldsFullContent(
    DriveMountScope scope,
    DriveOperationRecord operation,
  ) async {
    final downloaded = await provider.download(scope, operation.path);
    final download = downloaded.valueOrNull;
    if (!downloaded.isOk || download == null) return null;
    return await cryptoSha256Async(download.bytes) == operation.sha256;
  }

  Future<DriveWorkspaceSnapshot> _applyFlushSuccess({
    required DriveMountScope scope,
    required DriveWorkspaceSnapshot snapshot,
    required DriveOperationRecord operation,
    required RemoteDriveItem remote,
  }) async {
    final pending = _removePendingOperation(
      snapshot.pending,
      operation.operationId,
    );
    final files = {...snapshot.files};
    final current =
        files[operation.path.absolute] ?? _emptyFile(operation.path);
    final stillDirty =
        current.localRevision > operation.localRevision ||
        pending.any(
          (candidate) => candidate.path.absolute == operation.path.absolute,
        );
    files[operation.path.absolute] = current.copyWith(
      localSha256: current.localRevision == operation.localRevision
          ? operation.sha256
          : current.localSha256,
      remoteRevision: remote.revision,
      remoteSha256: remote.sha256,
      remoteSize: remote.size,
      status: stillDirty ? DriveSyncStatus.syncing : DriveSyncStatus.synced,
      dirty: stillDirty,
      providerDetails: null,
      clearAutoResolution: current.autoResolution == null,
      clearRetryAt: true,
      lastSyncedAt: now(),
    );
    return await _commitDerived(
      snapshot,
      snapshot.copyWith(files: files, pending: pending),
    );
  }

  /// Records a failed flush operation on its entry and persists the snapshot.
  /// A conditional-write mismatch becomes an explicit conflict (kept queued);
  /// an over-cap rejection fences `tooLargeForDrive` and DROPS the pending
  /// operation, local bytes kept (AC6); everything else records retry state.
  Future<DriveWorkspaceSnapshot> _recordFlushFailure(
    DriveMountScope scope,
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    String? baseRevision,
    DriveProviderException error,
  ) async {
    final files = {...snapshot.files};
    var current = files[operation.path.absolute];
    if (_isOperationIdConflict(error)) {
      // The server already recorded this operation_id under a different
      // fingerprint (e.g. a coalesced retry or an older fallback). Rotate
      // the pending operation's idempotency key so the next flush succeeds
      // instead of looping 409 forever.
      final rotatedId = operationId();
      print(
        '[fah][drive] rotated operation_id on 409 conflict: '
        '${operation.path.absolute} ${operation.operationId} -> $rotatedId',
      );
      final rotatedPending = [
        for (final op in snapshot.pending)
          if (op.operationId == operation.operationId)
            DriveOperationRecord(
              operationId: rotatedId,
              path: op.path,
              delete: op.delete,
              bytes: op.bytes,
              sha256: op.sha256,
              fingerprint: op.fingerprint,
              baseRevision: op.baseRevision,
              localRevision: op.localRevision,
              createdAt: op.createdAt,
              authGeneration: op.authGeneration,
              appendOffset: op.appendOffset,
              payloadSha256: op.payloadSha256,
            )
          else
            op,
      ];
      files[operation.path.absolute] = (current ?? _emptyFile(operation.path))
          .copyWith(
            status: DriveSyncStatus.syncing,
            dirty: true,
            providerDetails: null,
            clearRetryAt: true,
          );
      return await _commitDerived(
        snapshot,
        snapshot.copyWith(files: files, pending: rotatedPending),
      );
    } else if (error.kind == DriveErrorKind.preconditionFailed) {
      final remote = await provider.get(scope, operation.path);
      if (remote.isOk) {
        current = (current ?? _emptyFile(operation.path)).copyWith(
          remoteRevision: remote.value!.revision,
          remoteSha256: remote.value!.sha256,
          status: DriveSyncStatus.conflict,
          dirty: true,
          providerDetails: 'remote changed from the conditional base',
        );
      } else {
        current = (current ?? _emptyFile(operation.path)).copyWith(
          status: DriveSyncStatus.conflict,
          dirty: true,
          providerDetails: error.message,
        );
      }
    } else if (error.kind == DriveErrorKind.tooLarge && !operation.delete) {
      current = (current ?? _emptyFile(operation.path)).copyWith(
        status: DriveSyncStatus.tooLargeForDrive,
        dirty: false,
        providerDetails: error.message,
        retryAt: null,
      );
      files[operation.path.absolute] = current;
      return await _commitDerived(
        snapshot,
        snapshot.copyWith(
          files: files,
          pending: _removePendingOperation(
            snapshot.pending,
            operation.operationId,
          ),
        ),
      );
    } else {
      final syncState = DriveSyncState(
        status: DriveSyncStatus.syncing,
        dirty: true,
        localRevision: '${current?.localRevision ?? operation.localRevision}',
        baseRevision: baseRevision,
        operationId: operation.operationId,
      ).fromError(error, now: now());
      final retryAt = syncState.retryAt ?? _defaultFailureRetryAt(error);
      current = (current ?? _emptyFile(operation.path)).copyWith(
        status: syncState.status,
        dirty: true,
        providerDetails: error.message,
        retryAt: retryAt,
      );
    }
    files[operation.path.absolute] = current;
    return await _commitDerived(snapshot, snapshot.copyWith(files: files));
  }

  /// Pulls remote delta changes. A dirty path with a different remote revision
  /// becomes an explicit conflict and is NEVER overwritten automatically.
  ///
  /// In lazy mode (gh-2618) placeholders are recorded/updated from the change
  /// feed with metadata only — [DriveSyncProvider.download] is called solely
  /// for entries that already hold local (hydrated) content, so opened files
  /// stay current while unread files never cost bytes (I2).
  @override
  Future<DriveWorkspaceSnapshot> pull(
    DriveMountScope scope,
    CloudIdentity identity, {
    bool forceReconcile = false,
  }) => _withSyncLane(
    () => _pull(scope, identity, forceReconcile: forceReconcile),
  );

  Future<DriveWorkspaceSnapshot> _pull(
    DriveMountScope scope,
    CloudIdentity identity, {
    bool forceReconcile = false,
  }) async {
    _checkIdentity(scope, identity);
    final sw = Stopwatch()..start();
    final snapshot = await _loadLocked(scope.mountKey);
    final generations = Map<String, int>.of(_localMutationGeneration);
    final loadMs = sw.elapsedMilliseconds;
    // A full metadata replay from the earliest change ignores the stored
    // cursor: the platform changes feed is an updated_at snapshot, so a
    // cursor that ever passed a row without applying it (pending race,
    // mixed clock) would otherwise hide that update forever. Replaying all
    // rows is cheap (metadata only) and unchanged rows are no-ops.
    final result = await provider.changes(
      DriveChangesRequest(
        scope: scope,
        cursor: forceReconcile ? null : snapshot.cursor,
      ),
    );
    final changesMs = sw.elapsedMilliseconds - loadMs;
    if (!result.isOk) throw result.error!;
    final page = result.value!;
    final items = page.items;
    final files = {...snapshot.files};
    final mutations = <DrivePullMutation>[];
    var changed = await _collectPullUpdates(
      scope,
      snapshot,
      page,
      files,
      mutations,
    );
    if (await _appendPendingRepairs(snapshot, mutations)) changed = true;
    final mergeMs = sw.elapsedMilliseconds - loadMs - changesMs;
    final nextCursor = page.nextCursor;
    if (!changed && nextCursor == snapshot.cursor) {
      print(
        '[fah][drive] engine.pull: load=${loadMs}ms changes=${changesMs}ms '
        'items=${items.length} fullListing=${page.fullListing} '
        'merge=${mergeMs}ms unchanged — skip save',
      );
      return snapshot;
    }
    // Store FIRST (CAS), sandbox bytes second (thread PRRT_…38wu): a
    // concurrent-writer CAS failure must never leave mutated bytes behind a
    // stale `contentLocal=true` row — the mutations run only after this
    // save succeeded (UT-CAS-PULL-1). A post-save env failure is healed by
    // the contentLocal-miss probe in [_hydrate].
    final saved = await _commitDerived(
      snapshot,
      snapshot.copyWith(files: files, cursor: nextCursor),
    );
    final saveMs = sw.elapsedMilliseconds - loadMs - changesMs - mergeMs;
    await _applyPullMutations(snapshot, mutations, generations);
    print(
      '[fah][drive] engine.pull: load=${loadMs}ms changes=${changesMs}ms '
      'items=${items.length} fullListing=${page.fullListing} '
      'merge=${mergeMs}ms save=${saveMs}ms mutations=${mutations.length}',
    );
    if (_shouldAutoFlushAfterPull(saved)) {
      return _flush(scope, identity);
    }
    return saved;
  }

  Future<bool> _collectPullUpdates(
    DriveMountScope scope,
    DriveWorkspaceSnapshot snapshot,
    DriveChangesPage page,
    Map<String, DriveFileState> files,
    List<DrivePullMutation> mutations,
  ) async {
    var changed = false;
    var index = 0;
    for (final remote in page.items) {
      final update = await _pullRemoteItem(scope, snapshot, remote);
      if (update != null) changed = true;
      _mergePullUpdate(files, mutations, update);
      if (++index % 16 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    // Thread PRRT_…6NPw: a no-`changes` fallback page is the FULL live
    // listing (the `list` seam has no deleted-rows channel) — synced rows
    // absent from it are remotely deleted and run through the same deleted
    // fence the feed items use.
    if (page.fullListing) {
      for (final update in await _sweepFullListing(scope, snapshot, page)) {
        changed = true;
        _mergePullUpdate(files, mutations, update);
      }
    }
    return changed;
  }

  Future<bool> _appendPendingRepairs(
    DriveWorkspaceSnapshot snapshot,
    List<DrivePullMutation> mutations,
  ) async {
    var changed = false;
    // Pending uploads are the durable local truth even for a path absent
    // from the remote listing (a brand-new file). Repair any stale sandbox
    // copy through the SAME deferred-after-CAS channel as remote mutations;
    // healthy files cost only a hash check and are never rewritten.
    final pendingPaths = <String, DrivePath>{
      for (final operation in snapshot.pending)
        if (!operation.delete) operation.path.absolute: operation.path,
    };
    var index = 0;
    for (final entry in pendingPaths.entries) {
      if (mutations.any((mutation) => mutation.path.absolute == entry.key)) {
        continue;
      }
      final repair = await _pendingBytesRepair(snapshot, entry.value);
      if (repair != null) {
        mutations.add(repair);
        changed = true;
      }
      if (++index % 16 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    return changed;
  }

  /// True when the sandbox bytes of [path] must not be overwritten by a pull
  /// that started from [before]: a local write/delete/rename landed after the
  /// pull started, a newer local capture (higher localRevision) landed
  /// meanwhile, or the local file size moved away from the snapshot size
  /// without a pending operation. A pending operation alone is NOT a reason
  /// to skip: pull repairs a stale sandbox copy from the durable outbox
  /// through this channel.
  Future<bool> _shouldPreserveLocalOnPull(
    DriveWorkspaceSnapshot before,
    DrivePath path,
    Map<String, int> generations,
  ) async {
    // A local write/delete/rename landed after this pull started: the
    // local bytes are newer than anything this pull downloaded.
    if (_generationOf(path.absolute) != (generations[path.absolute] ?? 0)) {
      print(
        '[fah][drive] pull: preserve local mutation ${path.absolute} '
        '— skip remote write',
      );
      return true;
    }
    final latest = await _loadLocked(before.scopeKey);
    final latestRow = latest.files[path.absolute];
    final beforeRow = before.files[path.absolute];
    // A newer local capture (higher localRevision) landed meanwhile.
    if (latestRow != null &&
        latestRow.localRevision > (beforeRow?.localRevision ?? 0)) {
      print(
        '[fah][drive] pull: preserve newer local revision ${path.absolute} '
        '— skip remote write',
      );
      return true;
    }
    final old = before.files[path.absolute];
    final hasPending = before.pending.any(
      (op) => op.path.absolute == path.absolute,
    );
    if (old?.size != null && !hasPending) {
      final info = await env.fileInfo(path.absolute);
      final localSize = info.valueOrNull?.size;
      if (localSize != null && localSize != old!.size) {
        print(
          '[fah][drive] pull: preserve local newer ${path.absolute} '
          '(local=$localSize snapshot=${old.size}) — skip remote write',
        );
        return true;
      }
    }
    return false;
  }

  Future<void> _applyPullMutations(
    DriveWorkspaceSnapshot before,
    List<DrivePullMutation> mutations,
    Map<String, int> generations,
  ) async {
    var index = 0;
    for (final DrivePullMutation(:path, :bytes) in mutations) {
      if (index++ > 0 && index % 16 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      if (await _shouldPreserveLocalOnPull(before, path, generations)) {
        continue;
      }
      if (bytes == null) {
        (await env.remove(path.absolute, force: true)).getOrThrow();
      } else {
        await _writeLocal(path, bytes);
      }
    }
  }

  bool _shouldAutoFlushAfterPull(DriveWorkspaceSnapshot saved) =>
      autoResolve &&
      saved.pending.isNotEmpty &&
      saved.files.values.any((file) => file.status == DriveSyncStatus.conflict);

  /// Single merge point for per-item pull outcomes (the changes feed and
  /// the no-`changes` listing sweep): update the file map and defer the
  /// sandbox mutation until after the store CAS save.
  static void _mergePullUpdate(
    Map<String, DriveFileState> files,
    List<DrivePullMutation> mutations,
    DrivePullUpdate? update,
  ) {
    if (update == null) return;
    final (:key, :state, :mutation) = update;
    if (mutation != null) mutations.add(mutation);
    if (state == null) {
      files.remove(key);
    } else {
      files[key] = state;
    }
  }

  /// Thread PRRT_…6NPw: the no-`changes` fallback (a full listing) carries no
  /// tombstones, so a synced row missing from it is remotely deleted and runs
  /// through the same deleted fence as the `changes` path (clean placeholder
  /// → drop, dirty → conflict, hydrated → deferred remove). Local-only rows
  /// are skipped. Metadata-only — the sweep never downloads.
  Future<List<DrivePullUpdate>> _sweepFullListing(
    DriveMountScope scope,
    DriveWorkspaceSnapshot snapshot,
    DriveChangesPage page,
  ) async {
    final updates = <DrivePullUpdate>[];
    final live = page.items.map((item) => item.path.absolute).toSet();
    for (final entry in snapshot.files.entries) {
      final current = entry.value;
      if (current.remoteRevision == null || live.contains(entry.key)) {
        continue;
      }
      final update = await _pullRemoteItem(
        scope,
        snapshot,
        // Synthesized tombstone: the deleted fence reads only the path,
        // revision and deleted flag — never size/modifiedAt/mime.
        RemoteDriveItem(
          path: DrivePath.parse(entry.key),
          revision: current.remoteRevision,
          sha256: null,
          size: 0,
          modifiedAt: DateTime.utc(1970),
          deleted: true,
        ),
      );
      if (update != null) updates.add(update);
    }
    return updates;
  }

  /// `null` → no change; otherwise the keyed state (null drops the entry)
  /// plus the deferred sandbox mutation — applied by [pull] AFTER the
  /// store CAS save.
  Future<DrivePullUpdate?> _pullRemoteItem(
    DriveMountScope scope,
    DriveWorkspaceSnapshot snapshot,
    RemoteDriveItem remote,
  ) async {
    final path = remote.path;
    final current = snapshot.files[path.absolute] ?? _emptyFile(path);
    final raced = _pullRaceConflict(snapshot, path, remote, current);
    if (raced != null) {
      return (key: raced.key, state: raced.state, mutation: null);
    }
    if (remote.deleted) {
      return _pullRemoteDeleted(scope, snapshot, remote, current);
    }
    return _pullRemoteUpdate(scope, path, snapshot, remote, current);
  }

  /// A dirty path whose remote revision moved is an explicit conflict —
  /// NEVER overwritten automatically (AC4).
  DrivePullRaceConflict? _pullRaceConflict(
    DriveWorkspaceSnapshot snapshot,
    DrivePath path,
    RemoteDriveItem remote,
    DriveFileState current,
  ) {
    final hasLocal = snapshot.pending.any(
      (operation) => operation.path.absolute == path.absolute,
    );
    if (!hasLocal || remote.revision == current.remoteRevision) return null;
    return (
      key: path.absolute,
      state: current.copyWith(
        remoteRevision: remote.revision,
        remoteSha256: remote.sha256,
        status: DriveSyncStatus.conflict,
        dirty: true,
        providerDetails: 'remote delta raced a local edit',
      ),
    );
  }

  /// Remote deletion: a dirty entry in EITHER mode becomes an explicit
  /// conflict (E2), a clean never/under-hydrated placeholder is dropped with
  /// no ghost row (E8), everything else removes through the sandbox env — as a deferred
  /// mutation, after the store CAS save.
  Future<DrivePullUpdate?> _pullRemoteDeleted(
    DriveMountScope scope,
    DriveWorkspaceSnapshot snapshot,
    RemoteDriveItem remote,
    DriveFileState current,
  ) async {
    final path = remote.path;
    // The full-listing fallback replays the same absence/tombstone forever.
    // Once the bytes are gone, another pull must not restamp lastSyncedAt
    // and pretend that remote content changed again.
    if (!current.dirty &&
        current.status == DriveSyncStatus.synced &&
        current.remoteSha256 == null &&
        current.remoteRevision == remote.revision) {
      final local = await env.exists(path.absolute);
      if (local.isOk && local.valueOrNull == false) return null;
    }
    if (current.dirty) {
      return (
        key: path.absolute,
        state: current.copyWith(
          remoteRevision: remote.revision,
          remoteSha256: null,
          status: DriveSyncStatus.conflict,
          dirty: true,
          providerDetails: 'remote deleted while a local edit is pending',
        ),
        mutation: null,
      );
    }
    final known = snapshot.files[path.absolute] != null;
    if (mode == DriveSyncMode.lazy &&
        !current.dirty &&
        (!current.contentLocal || !known)) {
      return (key: path.absolute, state: null, mutation: null);
    }
    final (:state, bytes: _) = await _pullRemoteDelete(path, current, remote);
    final DrivePullMutation mutation = (path: path, bytes: null);
    return (key: path.absolute, state: state, mutation: mutation);
  }

  /// Replays every stale pending upload into the sandbox immediately. Pull
  /// uses the same per-path repair through its deferred-after-CAS mutation
  /// list; flush needs it synchronously BEFORE the outbox is drained.
  Future<void> _repairPendingUploads(DriveWorkspaceSnapshot snapshot) async {
    final paths = <String, DrivePath>{
      for (final operation in snapshot.pending)
        if (!operation.delete) operation.path.absolute: operation.path,
    };
    for (final path in paths.values) {
      final repair = await _pendingBytesRepair(snapshot, path);
      if (repair != null) await _writeLocal(path, repair.bytes!);
    }
  }

  /// Returns the newest pending upload bytes when the sandbox copy is
  /// missing or a strict truncated prefix of them. The outbox is the durable
  /// local truth while an upload is pending; replaying it heals copies
  /// already rolled back by the legacy full-listing bug without rewriting a
  /// healthy file — or a possibly newer divergent append — on every poll.
  Future<DrivePullMutation?> _pendingBytesRepair(
    DriveWorkspaceSnapshot snapshot,
    DrivePath path,
  ) async {
    DriveOperationRecord? pending;
    for (final operation in snapshot.pending) {
      if (operation.path.absolute == path.absolute) pending = operation;
    }
    if (pending == null || pending.delete) return null;
    // A suffix operation carries only the appended tail: writing it back
    // as the file would truncate the session. The full local bytes are the
    // truth for repair, and the head-repair path never needs them.
    if (pending.appendOffset != null) return null;
    final local = await env.readBinaryFile(path.absolute);
    final bytes = local.valueOrNull;
    if (bytes != null) {
      // A local append can land between the outbox snapshot and this read.
      // Only a missing file or a strict truncated PREFIX is provably stale;
      // a same-length or longer file is never truncated, so avoid hashing
      // multi-MB files synchronously on every pull/flush.
      if (!_isStrictPrefixOfPending(bytes, pending.bytes)) return null;
    }
    return (path: path, bytes: pending.bytes);
  }

  static bool _isStrictPrefixOfPending(Uint8List local, Uint8List pending) {
    if (local.length >= pending.length) return false;
    for (var i = 0; i < local.length; i++) {
      if (local[i] != pending[i]) return false;
    }
    return true;
  }

  /// Content update: an unchanged entry is a no-op; a remote-revision change
  /// on a `tooLargeForDrive` entry is fenced into an explicit conflict (AC6
  /// data-loss edge — the oversized local edit is never silently replaced);
  /// a lazy entry without local bytes records/updates the placeholder with
  /// metadata only (I2); everything else downloads as a deferred mutation.
  Future<DrivePullUpdate?> _pullRemoteUpdate(
    DriveMountScope scope,
    DrivePath path,
    DriveWorkspaceSnapshot snapshot,
    RemoteDriveItem remote,
    DriveFileState current,
  ) async {
    if (_isUnchangedRemoteUpdate(remote, current)) return null;
    // The full-listing fallback replays the SAME remote base row on every
    // poll. A dirty local file is already ahead of that base: downloading
    // the row rolls back its pending edit and can truncate an append-only
    // session. Only a revision ADVANCE is a conflict; the unchanged base
    // leaves local bytes alone.
    if (current.dirty && remote.revision == current.remoteRevision) {
      return null;
    }
    if (current.status == DriveSyncStatus.tooLargeForDrive &&
        remote.revision != current.remoteRevision) {
      return (
        key: path.absolute,
        state: current.copyWith(
          status: DriveSyncStatus.conflict,
          dirty: true,
          providerDetails: 'remote changed a too-large local file',
        ),
        mutation: null,
      );
    }
    // gh-2631 R5.3: remote directory items record as directory placeholders
    // in BOTH modes — the namespace has no folder bytes to download (I2),
    // and the Files listing presents them via [DriveFileState.isDirectory].
    // A local file replaced remotely by a directory drops its stale bytes
    // through the deferred mutation.
    if (remote.isDirectory) {
      return _directoryPullUpdate(path, current, remote);
    }
    final known = snapshot.files[path.absolute] != null;
    if (mode == DriveSyncMode.lazy && (!current.contentLocal || !known)) {
      return _lazyPullPlaceholder(path, current, remote);
    }
    final (:state, :bytes) = await _pullRemoteDownload(
      scope,
      path,
      current,
      remote,
    );
    return (
      key: path.absolute,
      state: state,
      mutation: (path: path, bytes: bytes),
    );
  }

  bool _isUnchangedRemoteUpdate(
    RemoteDriveItem remote,
    DriveFileState current,
  ) =>
      remote.revision == current.remoteRevision &&
      (remote.sha256 == current.localSha256 ||
          // An unchanged lazy placeholder is a no-op too. Rebuilding it
          // stamped lastSyncedAt=now on EVERY periodic pull, which looked
          // like remote content churn and reloaded the open chat forever.
          (!current.contentLocal &&
              !current.dirty &&
              remote.sha256 == current.remoteSha256));

  DrivePullUpdate _directoryPullUpdate(
    DrivePath path,
    DriveFileState current,
    RemoteDriveItem remote,
  ) => (
    key: path.absolute,
    state: DriveFileState(
      collisionKey: current.collisionKey,
      localRevision: current.localRevision,
      remoteRevision: remote.revision,
      remoteSha256: null,
      status: DriveSyncStatus.cloudOnly,
      dirty: false,
      contentLocal: false,
      size: 0,
      modifiedAt: remote.modifiedAt,
      isDirectory: true,
      lastSyncedAt: now(),
    ),
    mutation: current.contentLocal && !current.isDirectory
        ? (path: path, bytes: null)
        : null,
  );

  DrivePullUpdate _lazyPullPlaceholder(
    DrivePath path,
    DriveFileState current,
    RemoteDriveItem remote,
  ) => (
    key: path.absolute,
    state: DriveFileState(
      collisionKey: current.collisionKey,
      localRevision: current.localRevision,
      localSha256: current.localSha256,
      remoteRevision: remote.revision,
      remoteSha256: remote.sha256,
      status: DriveSyncStatus.cloudOnly,
      dirty: false,
      contentLocal: false,
      size: remote.size,
      modifiedAt: remote.modifiedAt,
      mime: remote.mime ?? current.mime,
      lastSyncedAt: now(),
    ),
    mutation: null,
  );

  Future<DrivePullDeleteOutcome> _pullRemoteDelete(
    DrivePath path,
    DriveFileState current,
    RemoteDriveItem remote,
  ) async => (
    state: current.copyWith(
      remoteRevision: remote.revision,
      clearRemoteSha256: true,
      status: DriveSyncStatus.synced,
      dirty: false,
      lastSyncedAt: now(),
    ),
    bytes: null,
  );

  Future<DrivePullDownloadOutcome> _pullRemoteDownload(
    DriveMountScope scope,
    DrivePath path,
    DriveFileState current,
    RemoteDriveItem remote,
  ) async {
    final result = await provider.download(scope, path);
    if (!result.isOk) throw result.error!;
    final download = result.value!;
    _validateDownloadHash(download);
    return (
      state: current.copyWith(
        localSha256: cryptoSha256(download.bytes),
        remoteRevision: remote.revision,
        remoteSha256: remote.sha256,
        status: DriveSyncStatus.synced,
        dirty: false,
        size: download.bytes.length,
        mime: remote.mime ?? current.mime,
        lastHydratedAt: now(),
        lastSyncedAt: now(),
      ),
      bytes: download.bytes,
    );
  }

  /// gh-2618 lazy mode: downloads the bytes for a placeholder exactly once,
  /// verifies the provider hash, writes through to the sandbox env and flips
  /// the entry to local content (AC2). Failures are typed
  /// [DriveProviderException]s recorded on the entry — a placeholder is never
  /// read as empty content and a failed hydration never leaves an empty file
  /// (I1/AC3). Concurrent calls for the same path single-flight into one
  /// download (E7); a call for already-local content never downloads.
  @override
  Future<DriveWorkspaceSnapshot> hydrate(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  ) {
    _checkIdentity(scope, identity);
    final key = '${scope.mountKey}\n${path.collisionKey}';
    final running = _inFlight[key];
    if (running != null) return running;
    final future = _withHydrateSlot(() => _hydrate(scope, identity, path));
    _inFlight[key] = future;
    // Side channel: the single-flight future's error must never surface as
    // an unhandled async error — callers of [hydrate] own it.
    unawaited(
      future
          .whenComplete(() => _inFlight.remove(key))
          .then<void>((_) {}, onError: (Object _) {}),
    );
    return future;
  }

  /// Maximum hydrations downloading at the same time.
  static const int _maxConcurrentHydrations = 4;
  int _activeHydrations = 0;
  final _hydrateWaiters = <Completer<void>>[];

  Future<DriveWorkspaceSnapshot> _withHydrateSlot(
    Future<DriveWorkspaceSnapshot> Function() action,
  ) async {
    if (_activeHydrations >= _maxConcurrentHydrations) {
      final waiter = Completer<void>();
      _hydrateWaiters.add(waiter);
      await waiter.future;
    }
    _activeHydrations++;
    try {
      return await action();
    } finally {
      _activeHydrations--;
      if (_hydrateWaiters.isNotEmpty) {
        _hydrateWaiters.removeAt(0).complete();
      }
    }
  }

  /// Writes one hydrated row back, merging into the LATEST snapshot on a
  /// storage-revision conflict. A listing hydrates many files in parallel;
  /// each save races the others, and a lost race used to fail the hydration
  /// (the row stayed a placeholder and the caller saw a typed error). Retry
  /// with the fresh revision instead.
  Future<DriveWorkspaceSnapshot> _saveMerged(
    DriveMountScope scope,
    DrivePath path,
    DriveFileState state,
  ) => _withStoreLock(() => _saveMergedLocked(scope, path, state));

  Future<DriveWorkspaceSnapshot> _saveMergedLocked(
    DriveMountScope scope,
    DrivePath path,
    DriveFileState state, {
    int attempts = 5,
  }) async {
    Object? lastError;
    for (var attempt = 0; attempt < attempts; attempt++) {
      final latest = await store.load(scope.mountKey);
      final files = {...latest.files, path.absolute: state};
      try {
        final saved = await store.save(
          latest.copyWith(files: files),
          expectedStorageRevision: latest.storageRevision,
        );
        _notifySnapshotSaved(scope.mountKey);
        return saved;
      } on DriveStoreConcurrencyException catch (error) {
        lastError = error;
      }
    }
    throw lastError!;
  }

  Future<DriveWorkspaceSnapshot> _hydrate(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  ) async {
    final snapshot = await _loadLocked(scope.mountKey);
    final generation = _generationOf(path.absolute);
    final current = snapshot.files[path.absolute];
    if (current == null) {
      throw const DriveProviderException(
        DriveErrorKind.notFound,
        'no drive entry to hydrate for path',
      );
    }
    if (current.contentLocal) {
      // Already on the device (hydrated or written here): the local copy is
      // the truth — no download (AC2 second-read case). Self-heal (thread
      // PRRT_…38wu): if a post-save sandbox failure stranded the row as
      // contentLocal with no bytes behind it, fall through and re-download
      // instead of failing typed notFound forever.
      final local = await env.exists(path.absolute);
      if (local.isOk && local.valueOrNull == true) return snapshot;
    }
    try {
      final result = await provider.download(scope, path);
      if (!result.isOk) throw result.error!;
      final download = result.value!;
      _validateDownloadHash(download);
      // A local write landed while the download was in flight: those bytes
      // are the local truth — never overwrite them with the placeholder's
      // remote content.
      if (_generationOf(path.absolute) != generation) {
        return await _loadLocked(scope.mountKey);
      }
      await _writeLocal(path, download.bytes);
      final files = {...snapshot.files};
      files[path.absolute] = current.copyWith(
        localSha256: cryptoSha256(download.bytes),
        remoteRevision: download.item.revision,
        remoteSha256: download.item.sha256,
        status: DriveSyncStatus.synced,
        size: download.bytes.length,
        mime: download.item.mime ?? current.mime,
        modifiedAt: download.item.modifiedAt,
        contentLocal: true,
        providerDetails: null,
        retryAt: null,
        lastHydratedAt: now(),
        lastSyncedAt: now(),
      );
      return await _saveMerged(scope, path, files[path.absolute]!);
    } on DriveProviderException catch (error) {
      // Record the typed failure on the placeholder (AC3), keep it a
      // placeholder, and surface the typed error to the caller.
      final state = DriveSyncState(
        status: current.status,
        dirty: false,
      ).fromError(error, now: now());
      final files = {...snapshot.files};
      files[path.absolute] = current.copyWith(
        status: state.status,
        providerDetails: error.message,
        retryAt: state.retryAt,
      );
      // Parallel hydrations can fail together. The error row must merge into
      // the latest store revision just like the success row above; saving the
      // stale snapshot would otherwise hide the real provider error behind a
      // DriveStoreConcurrencyException and abort the owning agent turn.
      await _saveMerged(scope, path, files[path.absolute]!);
      rethrow;
    }
  }

  /// gh-2618 I3: returns hydrated, synced, non-dirty content to placeholder
  /// state (oldest [DriveFileState.lastHydratedAt] first) until the total
  /// tracked bytes fit [budgetBytes]. Dirty/pending/conflicted/too-large
  /// entries are never evicted. Eviction removes the local bytes from the
  /// sandbox env but keeps the cloud metadata — the file remains visible and
  /// re-hydratable.
  @override
  Future<DriveWorkspaceSnapshot> evictToBudget(
    DriveMountScope scope,
    CloudIdentity identity,
    int budgetBytes,
  ) => _withStoreLock(() => _evictToBudget(scope, identity, budgetBytes));

  Future<DriveWorkspaceSnapshot> _evictToBudget(
    DriveMountScope scope,
    CloudIdentity identity,
    int budgetBytes,
  ) async {
    _checkIdentity(scope, identity);
    final snapshot = await store.load(scope.mountKey);
    final candidates =
        snapshot.files.entries.where((entry) => entry.value.evictable).toList()
          ..sort(
            (a, b) => (a.value.lastHydratedAt ?? DateTime.utc(1970)).compareTo(
              b.value.lastHydratedAt ?? DateTime.utc(1970),
            ),
          );
    var tracked = candidates.fold<int>(
      0,
      (sum, entry) => sum + (entry.value.size ?? 0),
    );
    if (tracked <= budgetBytes) return snapshot;
    final files = {...snapshot.files};
    final evicted = <String>[];
    for (final candidate in candidates) {
      if (tracked <= budgetBytes) break;
      final value = candidate.value;
      files[candidate.key] = DriveFileState(
        collisionKey: value.collisionKey,
        localRevision: value.localRevision,
        localSha256: value.localSha256,
        remoteRevision: value.remoteRevision,
        remoteSha256: value.remoteSha256,
        status: DriveSyncStatus.cloudOnly,
        dirty: false,
        contentLocal: false,
        size: value.size,
        modifiedAt: value.modifiedAt,
        mime: value.mime,
        lastSyncedAt: value.lastSyncedAt,
      );
      tracked -= value.size ?? 0;
      evicted.add(candidate.key);
    }
    // Store FIRST (CAS), sandbox bytes second (thread PRRT_…38wu): on a
    // concurrent-writer CAS failure the bytes are still behind their
    // contentLocal=true rows — the old order stranded them as permanent
    // typed notFounds.
    final saved = await _commitDerivedLocked(
      snapshot,
      snapshot.copyWith(files: files),
    );
    for (final key in evicted) {
      (await env.remove(key, force: true)).getOrThrow();
    }
    return saved;
  }

  static void _validateDownloadHash(RemoteDriveDownload download) {
    final expected = download.item.sha256;
    if (expected != null && cryptoSha256(download.bytes) != expected) {
      throw const DriveProviderException(
        DriveErrorKind.invalidResponse,
        'downloaded bytes do not match provider hash',
      );
    }
  }

  @override
  Future<DriveWorkspaceSnapshot> resolveConflictKeepLocal(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  ) => _withSyncLane(
    () =>
        _withStoreLock(() => _resolveConflictKeepLocal(scope, identity, path)),
  );

  Future<DriveWorkspaceSnapshot> _resolveConflictKeepLocal(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  ) async {
    _checkIdentity(scope, identity);
    var snapshot = await store.load(scope.mountKey);
    final current = snapshot.files[path.absolute];
    if (current?.status != DriveSyncStatus.conflict) {
      throw StateError('path is not in conflict');
    }
    final files = {...snapshot.files};
    files[path.absolute] = current!.copyWith(
      status: DriveSyncStatus.syncing,
      dirty: true,
      providerDetails: 'explicit keep-local resolution',
    );
    return await _commitDerivedLocked(
      snapshot,
      snapshot.copyWith(files: files),
    );
  }

  @override
  Future<DriveWorkspaceSnapshot> resolveConflictAcceptRemote(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  ) => _withSyncLane(() => _resolveConflictAcceptRemote(scope, identity, path));

  Future<DriveWorkspaceSnapshot> _resolveConflictAcceptRemote(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  ) async {
    _checkIdentity(scope, identity);
    var snapshot = await store.load(scope.mountKey);
    if (snapshot.files[path.absolute]?.status != DriveSyncStatus.conflict) {
      throw StateError('path is not in conflict');
    }
    final pending = snapshot.pending
        .where((operation) => operation.path.absolute != path.absolute)
        .toList();
    final files = {...snapshot.files};
    files[path.absolute] = snapshot.files[path.absolute]!.copyWith(
      status: DriveSyncStatus.syncing,
      dirty: false,
      providerDetails: 'explicit accept-remote resolution',
    );
    snapshot = await _commitDerived(
      snapshot,
      snapshot.copyWith(files: files, pending: pending),
    );
    final download = await provider.download(scope, path);
    if (!download.isOk) throw download.error!;
    await _writeLocal(path, download.value!.bytes);
    files[path.absolute] = files[path.absolute]!.copyWith(
      localSha256: cryptoSha256(download.value!.bytes),
      remoteRevision: download.value!.item.revision,
      remoteSha256: download.value!.item.sha256,
      status: DriveSyncStatus.synced,
      dirty: false,
      lastSyncedAt: now(),
    );
    return await _commitDerived(snapshot, snapshot.copyWith(files: files));
  }

  /// Whether [bytes] (the full new local content of [path]) is a pure
  /// append over the known remote revision: an append-only session log
  /// whose prefix hashes to the remote sha. Null = a full-content
  /// operation (the legacy shape).
  Future<int?> _appendSuffixOffset(
    DrivePath path,
    Uint8List bytes,
    DriveFileState? previous,
  ) async {
    if (provider is! DriveAppendProvider) return null;
    if (!_isSessionLog(path) || previous == null) return null;
    final remoteSize = previous.remoteSize;
    final remoteSha = previous.remoteSha256;
    if (remoteSize == null || remoteSize <= 0 || remoteSha == null) {
      return null;
    }
    if (bytes.length <= remoteSize) return null;
    if (_driveRevisionNumber(previous.remoteRevision) == null) return null;
    // The prefix is the whole remote session log (17 MB on the owner's
    // main session). A synchronous SHA-256 here froze the Flutter web main
    // thread on every capture of that file, stalling voice mic delivery.
    if (await cryptoSha256Async(Uint8List.sublistView(bytes, 0, remoteSize)) !=
        remoteSha) {
      return null;
    }
    return remoteSize;
  }

  /// The suffix operation: `bytes` is ONLY the appended tail while `sha256`
  /// stays the FULL local content hash.
  static List<DriveOperationRecord> _removePendingOperation(
    List<DriveOperationRecord> pending,
    String operationId,
  ) {
    final next = [...pending];
    final idx = next.indexWhere((op) => op.operationId == operationId);
    if (idx >= 0) next.removeAt(idx);
    return next;
  }

  DateTime? _defaultFailureRetryAt(DriveProviderException error) {
    if (error.kind == DriveErrorKind.transient && error.statusCode == 409) {
      return now().add(const Duration(seconds: 30));
    }
    return switch (error.kind) {
      DriveErrorKind.quotaExceeded ||
      DriveErrorKind.inactivePlan ||
      DriveErrorKind.providerReauthRequired => now().add(
        const Duration(minutes: 5),
      ),
      DriveErrorKind.rateLimited => now().add(const Duration(seconds: 30)),
      _ => null,
    };
  }

  DriveOperationRecord _newAppendOperation({
    required DriveMountScope scope,
    required DrivePath path,
    required Uint8List fullBytes,
    String? fullSha256,
    required int suffixOffset,
    required String? baseRevision,
    required int localRevision,
    required int authGeneration,
    String? operationId,
  }) {
    final id = operationId ?? this.operationId();
    final request = DriveUploadRequest(
      scope: scope,
      path: path,
      bytes: fullBytes,
      sha256: fullSha256,
      operationId: id,
      baseRevision: baseRevision,
      authGeneration: authGeneration,
    );
    final suffix = Uint8List.sublistView(fullBytes, suffixOffset);
    return DriveOperationRecord(
      operationId: id,
      path: path,
      bytes: suffix,
      sha256: request.sha256,
      payloadSha256: cryptoSha256(suffix),
      appendOffset: suffixOffset,
      fingerprint: driveOperationFingerprint(request),
      baseRevision: baseRevision,
      localRevision: localRevision,
      authGeneration: authGeneration,
      createdAt: now(),
    );
  }

  /// The full local bytes behind a suffix operation, re-read from the
  /// sandbox and verified against the operation's full-content hash.
  Future<Uint8List?> _localFullBytesFor(DriveOperationRecord operation) async {
    final local = await env.readBinaryFile(operation.path.absolute);
    final bytes = local.valueOrNull;
    if (bytes == null || await cryptoSha256Async(bytes) != operation.sha256) {
      return null;
    }
    return bytes;
  }

  DriveOperationRecord _newOperation({
    required DriveMountScope scope,
    required DrivePath path,
    required Uint8List bytes,
    String? sha256,
    required String? baseRevision,
    required int localRevision,
    required int authGeneration,
    bool delete = false,
    String? operationId,
  }) {
    final id = operationId ?? this.operationId();
    final request = DriveUploadRequest(
      scope: scope,
      path: path,
      bytes: bytes,
      sha256: sha256,
      operationId: id,
      baseRevision: baseRevision,
      authGeneration: authGeneration,
    );
    return DriveOperationRecord(
      operationId: id,
      path: path,
      bytes: bytes,
      // DriveUploadRequest already hashes the payload for its fingerprint
      // metadata; do not scan a large session a second time here.
      sha256: request.sha256,
      fingerprint: driveOperationFingerprint(request),
      baseRevision: baseRevision,
      localRevision: localRevision,
      authGeneration: authGeneration,
      createdAt: now(),
      delete: delete,
    );
  }

  void _checkIdentity(DriveMountScope scope, CloudIdentity identity) {
    identity.validate();
    final expected = DriveMountScope.forIdentity(
      providerId: scope.providerId,
      connectionId: scope.connectionId,
      identity: identity,
      mount: scope.mount,
    );
    if (scope.mountKey != expected.mountKey) {
      throw const FormatException('cloud identity does not match drive scope');
    }
  }

  void _checkCollision(DriveWorkspaceSnapshot snapshot, DrivePath path) {
    for (final entry in snapshot.files.entries) {
      if (entry.key != path.absolute &&
          entry.value.collisionKey == path.collisionKey) {
        throw FormatException('Unicode/case path collision: ${path.absolute}');
      }
    }
  }

  DriveFileState _emptyFile(DrivePath path) =>
      DriveFileState(collisionKey: path.collisionKey, localRevision: 0);

  Future<void> _writeLocal(DrivePath path, Uint8List bytes) async {
    if (!path.isRoot) {
      (await env.createDir(path.parent.absolute)).getOrThrow();
    }
    (await env.writeBinaryFile(path.absolute, bytes)).getOrThrow();
  }

  static String _defaultOperationId() {
    final seed = '${DateTime.now().microsecondsSinceEpoch}';
    return 'op-${sha256.convert(utf8.encode(seed)).toString().substring(0, 24)}';
  }
}

int? _driveRevisionNumber(String? raw) {
  if (raw == null) return null;
  final direct = int.tryParse(raw);
  if (direct != null) return direct;
  final match = RegExp(r'(\d+)$').firstMatch(raw);
  return match == null ? null : int.tryParse(match.group(1)!);
}
