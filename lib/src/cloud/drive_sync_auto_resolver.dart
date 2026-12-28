part of 'drive_sync_engine.dart';

typedef _DriveAutoResolution = ({
  DriveWorkspaceSnapshot snapshot,
  bool resolved,
});

/// Automatic conflict handling is intentionally part of the engine, not a UI
/// callback. Every path below either advances/rebases the FIFO head or leaves
/// its durable bytes in place for a later retry.
extension on DriveSyncEngine {
  /// The full-content view of a pending head: suffix operations are
  /// rebuilt from the sandbox file (verified against the operation's full
  /// sha). Null when the local bytes are gone/changed — the head cannot be
  /// merged and stays parked for the next retry.
  Future<DriveOperationRecord?> _materializeAppendHead(
    DriveOperationRecord operation,
  ) async {
    if (operation.appendOffset == null) return operation;
    final full = await _localFullBytesFor(operation);
    if (full == null) return null;
    return DriveOperationRecord(
      operationId: operation.operationId,
      path: operation.path,
      bytes: full,
      sha256: operation.sha256,
      fingerprint: operation.fingerprint,
      baseRevision: operation.baseRevision,
      localRevision: operation.localRevision,
      authGeneration: operation.authGeneration,
      createdAt: operation.createdAt,
    );
  }

  /// An append-derived head is materialized from the local sandbox file.
  /// Size equality alone is NOT proof that the remote holds this content:
  /// another client may have appended a different suffix of equal length.
  /// Download and hash the remote bytes against the full local hash.
  /// Returns the completed resolution when the remote already holds the
  /// full local content, otherwise null.
  Future<_DriveAutoResolution?> _reconcileAppendByContent(
    DriveMountScope scope,
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    RemoteDriveItem item,
  ) async {
    final suffix = snapshot.pending.first.appendOffset != null;
    if (operation.delete || !suffix || item.size != operation.bytes.length) {
      return null;
    }
    final match = await _remoteHoldsFullContent(scope, operation);
    print(
      '[fah][drive] append conflict reconcile ${operation.path.absolute}: '
      'remoteSize=${item.size} localSize=${operation.bytes.length} '
      'contentMatch=${match ?? 'unknown'}',
    );
    if (!(match ?? false)) return null;
    return (
      snapshot: await _autoCompleteWithoutRevision(
        snapshot,
        operation,
        RemoteDriveItem(
          path: item.path,
          revision: item.revision,
          sha256: operation.sha256,
          size: item.size,
          modifiedAt: item.modifiedAt,
        ),
        resolution: 'identical content already on Drive',
      ),
      resolved: true,
    );
  }

  Future<_DriveAutoResolution> _autoResolveHead(
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
  ) async {
    // A suffix operation stores only the appended tail; every resolution
    // path below compares/merges the LOCAL FILE's full content, so
    // materialize it from the sandbox first (the durable outbox shape stays
    // tiny for the streaming append case).
    final operation = await _materializeAppendHead(snapshot.pending.first);
    if (operation == null) return (snapshot: snapshot, resolved: false);
    final path = operation.path;
    final current = snapshot.files[path.absolute] ?? _emptyFile(path);
    final remote = await provider.get(scope, path);
    if (!remote.isOk) {
      return _autoResolveRemoteError(
        scope,
        identity,
        snapshot,
        operation,
        remote.error!,
      );
    }
    final item = remote.value!;
    if (!operation.delete && item.sha256 == operation.sha256) {
      return (
        snapshot: await _autoCompleteWithoutRevision(
          snapshot,
          operation,
          item,
          resolution: 'identical content already on Drive',
        ),
        resolved: true,
      );
    }
    // An append-derived head is materialized from the local sandbox file.
    // Size equality alone is NOT proof that the remote holds this content:
    // another client may have appended a different suffix of equal length.
    // Download and hash the remote bytes against the full local hash.
    final reconciled = await _reconcileAppendByContent(
      scope,
      snapshot,
      operation,
      item,
    );
    if (reconciled != null) return reconciled;
    if (item.revision == operation.baseRevision) {
      return _retryUnchangedRemoteBase(snapshot, operation, current);
    }
    final downloaded = await provider.download(scope, path);
    if (!downloaded.isOk) {
      return (
        snapshot: await _recordFlushFailure(
          scope,
          snapshot,
          operation,
          operation.baseRevision,
          downloaded.error!,
        ),
        resolved: false,
      );
    }
    final download = downloaded.value!;
    DriveSyncEngine._validateDownloadHash(download);
    return _autoResolveDownloaded(
      scope,
      identity,
      snapshot,
      operation,
      item,
      download.bytes,
      download.item,
    );
  }

  Future<_DriveAutoResolution> _autoResolveRemoteError(
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    DriveProviderException error,
  ) async {
    if (error.kind != DriveErrorKind.notFound) {
      return (
        snapshot: await _recordFlushFailure(
          scope,
          snapshot,
          operation,
          operation.baseRevision,
          error,
        ),
        resolved: false,
      );
    }
    if (operation.delete) {
      return (
        snapshot: await _autoCompleteWithoutRevision(
          snapshot,
          operation,
          null,
          resolution: 'delete already absent remotely',
        ),
        resolved: true,
      );
    }
    return (
      snapshot: await _autoRebaseUpload(
        scope,
        identity,
        snapshot,
        operation,
        operation.bytes,
        null,
        null,
        'local content kept; remote file was absent',
      ),
      resolved: true,
    );
  }

  Future<_DriveAutoResolution> _retryUnchangedRemoteBase(
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    DriveFileState current,
  ) async {
    final path = operation.path;
    final files = {...snapshot.files};
    files[path.absolute] = current.copyWith(
      status: DriveSyncStatus.syncing,
      dirty: true,
      providerDetails: 'unchanged remote base; retrying conditional write',
    );
    return (
      snapshot: await _commitDerived(snapshot, snapshot.copyWith(files: files)),
      resolved: true,
    );
  }

  Future<_DriveAutoResolution> _autoResolveDownloaded(
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    RemoteDriveItem item,
    Uint8List remoteBytes,
    RemoteDriveItem remoteItem,
  ) async {
    final path = operation.path;
    final current = snapshot.files[path.absolute] ?? _emptyFile(path);
    final remoteSha = cryptoSha256(remoteBytes);
    if (operation.delete) {
      return (
        snapshot: await _autoAcceptRemote(
          snapshot,
          operation,
          remoteItem,
          remoteBytes,
          'newer remote content kept; stale delete dropped',
        ),
        resolved: true,
      );
    }
    if (remoteSha == operation.sha256) {
      return (
        snapshot: await _autoCompleteWithoutRevision(
          snapshot,
          operation,
          remoteItem,
          resolution: 'identical content already on Drive',
        ),
        resolved: true,
      );
    }
    final sessionMerge = _tryMergeSession(operation.bytes, remoteBytes, path);
    if (sessionMerge != null) {
      try {
        return await _autoResolveSessionMerge(
          scope,
          identity,
          snapshot,
          operation,
          remoteItem,
          remoteBytes,
          remoteSha,
          sessionMerge,
        );
      } on _DriveAutoBackupFailure catch (error) {
        return _backupPendingResolution(snapshot, current, path, error.message);
      }
    }
    final localWins = operation.sha256.compareTo(remoteSha) < 0;
    try {
      if (localWins) {
        await _backupConflictBytes(scope, identity, path, remoteBytes);
        return (
          snapshot: await _autoRebaseUpload(
            scope,
            identity,
            snapshot,
            operation,
            operation.bytes,
            remoteItem.revision,
            remoteSha,
            'deterministic local winner; remote loser backed up',
          ),
          resolved: true,
        );
      }
      await _backupConflictBytes(scope, identity, path, operation.bytes);
      return (
        snapshot: await _autoAcceptRemote(
          snapshot,
          operation,
          remoteItem,
          remoteBytes,
          'deterministic remote winner; local loser backed up',
        ),
        resolved: true,
      );
    } on _DriveAutoBackupFailure catch (error) {
      return _backupPendingResolution(snapshot, current, path, error.message);
    }
  }

  Future<_DriveAutoResolution> _autoResolveSessionMerge(
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    RemoteDriveItem remoteItem,
    Uint8List remoteBytes,
    String remoteSha,
    SessionJsonlMergeResult sessionMerge,
  ) async {
    final path = operation.path;
    if (sessionMerge.remoteExtendsLocal && !sessionMerge.hasDivergentRecords) {
      return (
        snapshot: await _autoAcceptRemote(
          snapshot,
          operation,
          remoteItem,
          remoteBytes,
          'remote session already contains every local record',
        ),
        resolved: true,
      );
    }
    if (sessionMerge.localNeedsBackup) {
      await _backupConflictBytes(scope, identity, path, operation.bytes);
    }
    if (sessionMerge.remoteNeedsBackup) {
      await _backupConflictBytes(scope, identity, path, remoteBytes);
    }
    if (cryptoSha256(sessionMerge.bytes) == remoteSha) {
      return (
        snapshot: await _autoAcceptRemote(
          snapshot,
          operation,
          remoteItem,
          remoteBytes,
          'session records merged; divergent payloads backed up',
        ),
        resolved: true,
      );
    }
    return (
      snapshot: await _autoRebaseUpload(
        scope,
        identity,
        snapshot,
        operation,
        sessionMerge.bytes,
        remoteItem.revision,
        remoteSha,
        sessionMerge.hasDivergentRecords
            ? 'session records merged; divergent payloads backed up'
            : 'session records merged by unique id',
      ),
      resolved: true,
    );
  }

  Future<_DriveAutoResolution> _backupPendingResolution(
    DriveWorkspaceSnapshot snapshot,
    DriveFileState current,
    DrivePath path,
    String message,
  ) async {
    final files = {...snapshot.files};
    files[path.absolute] = current.copyWith(
      status: DriveSyncStatus.syncing,
      dirty: true,
      providerDetails:
          'conflict backup pending; original bytes retained ($message)',
      retryAt: now().add(const Duration(seconds: 1)),
      clearAutoResolution: true,
    );
    return (
      snapshot: await _commitDerived(snapshot, snapshot.copyWith(files: files)),
      resolved: false,
    );
  }

  SessionJsonlMergeResult? _tryMergeSession(
    Uint8List local,
    Uint8List remote,
    DrivePath path,
  ) {
    if (path.name?.endsWith('.jsonl') != true) return null;
    try {
      // mergeSessionJsonlDetailed validates both headers and matching session
      // ids. Any other JSONL is binary/unknown for conflict purposes.
      return mergeSessionJsonlDetailed(local, remote);
    } on Object {
      return null;
    }
  }

  Future<DriveWorkspaceSnapshot> _autoRebaseUpload(
    DriveMountScope scope,
    CloudIdentity identity,
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    Uint8List bytes,
    String? remoteRevision,
    String? remoteSha,
    String resolution,
  ) async {
    final path = operation.path;
    final replacement = _newOperation(
      scope: scope,
      path: path,
      bytes: bytes,
      baseRevision: remoteRevision,
      localRevision: operation.localRevision,
      authGeneration: identity.authGeneration,
    );
    final pending = [...snapshot.pending]..[0] = replacement;
    final current = snapshot.files[path.absolute] ?? _emptyFile(path);
    final files = {...snapshot.files};
    files[path.absolute] = current.copyWith(
      remoteRevision: remoteRevision,
      clearRemoteRevision: remoteRevision == null,
      remoteSha256: remoteSha,
      clearRemoteSha256: remoteSha == null,
      status: DriveSyncStatus.syncing,
      dirty: true,
      providerDetails: 'automatic conflict resolution pending upload',
      autoResolution: resolution,
      clearRetryAt: true,
    );
    final saved = await _commitDerived(
      snapshot,
      snapshot.copyWith(files: files, pending: pending),
    );
    if (_autoHeadOwnsLocalContent(snapshot, operation)) {
      await _writeLocal(path, bytes);
    }
    return saved;
  }

  Future<DriveWorkspaceSnapshot> _autoAcceptRemote(
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    RemoteDriveItem remote,
    Uint8List bytes,
    String resolution,
  ) async {
    final path = operation.path;
    final ownsLocal = _autoHeadOwnsLocalContent(snapshot, operation);
    final pending = [...snapshot.pending]..removeAt(0);
    final current = snapshot.files[path.absolute] ?? _emptyFile(path);
    final files = {...snapshot.files};
    files[path.absolute] = current.copyWith(
      localSha256: ownsLocal ? remoteShaOrBytes(remote, bytes) : null,
      remoteRevision: remote.revision,
      remoteSha256: remote.sha256 ?? cryptoSha256(bytes),
      status: ownsLocal ? DriveSyncStatus.synced : DriveSyncStatus.syncing,
      dirty: !ownsLocal,
      providerDetails: 'automatic conflict resolution complete',
      autoResolution: resolution,
      clearRetryAt: true,
      contentLocal: ownsLocal ? true : current.contentLocal,
      size: ownsLocal ? bytes.length : current.size,
      lastHydratedAt: ownsLocal ? now() : current.lastHydratedAt,
      lastSyncedAt: ownsLocal ? now() : current.lastSyncedAt,
    );
    final saved = await _commitDerived(
      snapshot,
      snapshot.copyWith(files: files, pending: pending),
    );
    if (ownsLocal) await _writeLocal(path, bytes);
    return saved;
  }

  Future<DriveWorkspaceSnapshot> _autoCompleteWithoutRevision(
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
    RemoteDriveItem? remote, {
    required String resolution,
  }) async {
    final path = operation.path;
    final ownsLocal = _autoHeadOwnsLocalContent(snapshot, operation);
    final pending = [...snapshot.pending]..removeAt(0);
    final current = snapshot.files[path.absolute] ?? _emptyFile(path);
    final files = {...snapshot.files};
    files[path.absolute] = current.copyWith(
      localSha256: operation.delete || !ownsLocal ? null : operation.sha256,
      remoteRevision: remote?.revision,
      remoteSha256: remote?.sha256,
      clearRemoteSha256: remote?.sha256 == null,
      status: ownsLocal ? DriveSyncStatus.synced : DriveSyncStatus.syncing,
      dirty: !ownsLocal,
      providerDetails: 'automatic conflict resolution complete',
      autoResolution: resolution,
      clearRetryAt: true,
      contentLocal: operation.delete && ownsLocal
          ? false
          : current.contentLocal,
      size: operation.delete && ownsLocal ? 0 : current.size,
      lastSyncedAt: ownsLocal ? now() : current.lastSyncedAt,
    );
    return await _commitDerived(
      snapshot,
      snapshot.copyWith(files: files, pending: pending),
    );
  }

  bool _autoHeadOwnsLocalContent(
    DriveWorkspaceSnapshot snapshot,
    DriveOperationRecord operation,
  ) {
    final current = snapshot.files[operation.path.absolute];
    if (current != null && current.localRevision > operation.localRevision) {
      return false;
    }
    return !snapshot.pending
        .skip(1)
        .any((candidate) => candidate.path.absolute == operation.path.absolute);
  }

  String remoteShaOrBytes(RemoteDriveItem remote, Uint8List bytes) =>
      remote.sha256 ?? cryptoSha256(bytes);

  Future<void> _backupConflictBytes(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath original,
    Uint8List bytes,
  ) async {
    final loserSha = cryptoSha256(bytes);
    final backupName =
        '${cryptoSha256(utf8.encode(original.collisionKey)).substring(0, 24)}-'
        '${loserSha.substring(0, 20)}.bin';
    final relative =
        '/drive/.fah/conflict-backups/${scope.mountKey.substring(0, 16)}/'
        '$backupName';
    try {
      final existing = await env.readBinaryFile(relative);
      final present = existing.isOk && existing.valueOrNull != null;
      if (!present || cryptoSha256(existing.valueOrNull!) != loserSha) {
        if (present) {
          throw StateError('local conflict backup hash mismatch');
        }
        final parent = relative.substring(0, relative.lastIndexOf('/'));
        (await env.createDir(parent)).getOrThrow();
        (await env.writeBinaryFile(relative, bytes)).getOrThrow();
      }
      final backupPath = DrivePath.parse(relative);
      provider.capabilities.requireUpload(bytes.length);
      final operationId =
          'backup-${cryptoSha256(utf8.encode('${scope.mountKey}\n$relative')).substring(0, 40)}';
      final uploaded = await provider.upload(
        DriveUploadRequest(
          scope: scope,
          path: backupPath,
          bytes: bytes,
          operationId: operationId,
          baseRevision: null,
          authGeneration: identity.authGeneration,
        ),
      );
      if (uploaded.isOk) return;
      if (uploaded.error!.kind == DriveErrorKind.preconditionFailed) {
        // A prior attempt may have committed before its response was lost.
        final existingRemote = await provider.get(scope, backupPath);
        if (existingRemote.isOk && existingRemote.value!.sha256 == loserSha) {
          return;
        }
      }
      throw uploaded.error!;
    } on Object catch (error) {
      throw _DriveAutoBackupFailure('$error');
    }
  }
}

final class _DriveAutoBackupFailure implements Exception {
  const _DriveAutoBackupFailure(this.message);
  final String message;
}
