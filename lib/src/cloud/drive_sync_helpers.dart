import 'dart:convert';
import 'dart:typed_data';

import '../product/fa_product_config.dart' show CloudIdentity;
import 'drive_contract.dart';
import 'drive_sync_store.dart';

/// Pure helpers of the drive sync engine (snapshot rebase, pending-operation
/// bookkeeping, session-log/append classification, pull-update merging).
///
/// They live in their own library, not a `part`, so the engine library and
/// its part file stay under the aggregate loc ceiling (issue #1234).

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

bool driveSameFile(DriveFileState? a, DriveFileState? b) {
  if (a == null || b == null) return a == null && b == null;
  if (identical(a, b)) return true;
  return jsonEncode(a.toJson()) == jsonEncode(b.toJson());
}

bool driveSameOperation(DriveOperationRecord a, DriveOperationRecord b) =>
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
DriveWorkspaceSnapshot rebaseDriveSnapshot(
  DriveWorkspaceSnapshot base,
  DriveWorkspaceSnapshot desired,
  DriveWorkspaceSnapshot latest,
) {
  final files = rebaseDriveFiles(base, desired, latest);
  final pending = rebaseDrivePending(base, desired, latest);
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

Map<String, DriveFileState> rebaseDriveFiles(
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
    if (driveSameFile(b, d)) continue;
    if (driveSameFile(l, b)) {
      if (d == null) {
        files.remove(key);
      } else {
        files[key] = d;
      }
      continue;
    }
    if (d == null || l == null) continue; // latest removal/insert wins
    files[key] = rebaseDriveConflictedFile(latest, key, b, d, l);
  }

  return files;
}

/// Rebases one path whose operation changed it and whose latest value
/// diverged from [b] as well (both sides changed the same path).
DriveFileState rebaseDriveConflictedFile(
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

List<DriveOperationRecord> rebaseDrivePending(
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
    if (!driveSameOperation(current, entry.value)) continue; // newer coalesced
    if (d == null) {
      pending.removeAt(index);
    } else if (!driveSameOperation(d, entry.value)) {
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

bool driveIsPausedForRetry(DriveFileState? file, DateTime currentTime) {
  final retryAt = file?.retryAt;
  return retryAt != null && retryAt.isAfter(currentTime);
}

bool driveIsSessionLog(DrivePath path) {
  final segments = path.segments;
  return segments.length >= 2 &&
      segments[segments.length - 2] == 'sessions' &&
      segments.last.endsWith('.jsonl');
}

bool driveIsOperationIdConflict(DriveProviderException? error) {
  if (error == null) return false;
  final msg = error.message.toLowerCase();
  return msg.contains('operation_id_conflict') ||
      msg.contains('operation_id was already used');
}

bool driveShouldFallbackFromAppendFailure(DriveProviderException? error) {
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

bool driveIsShorterSessionLog(
  DriveOperationRecord operation,
  DriveFileState? file,
) {
  if (!driveIsSessionLog(operation.path)) return false;
  final remoteSize = file?.remoteSize;
  final remoteSha = file?.remoteSha256;
  if (remoteSize == null || remoteSize <= 0 || remoteSha == null) {
    return false;
  }
  return operation.bytes.length < remoteSize && operation.sha256 != remoteSha;
}

bool driveCanAppendTail(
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

/// Single merge point for per-item pull outcomes (the changes feed and
/// the no-`changes` listing sweep): update the file map and defer the
/// sandbox mutation until after the store CAS save.
void mergeDrivePullUpdate(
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

bool driveIsStrictPrefixOfPending(Uint8List local, Uint8List pending) {
  if (local.length >= pending.length) return false;
  for (var i = 0; i < local.length; i++) {
    if (local[i] != pending[i]) return false;
  }
  return true;
}

void validateDriveDownloadHash(RemoteDriveDownload download) {
  final expected = download.item.sha256;
  if (expected != null && cryptoSha256(download.bytes) != expected) {
    throw const DriveProviderException(
      DriveErrorKind.invalidResponse,
      'downloaded bytes do not match provider hash',
    );
  }
}

List<DriveOperationRecord> removeDrivePendingOperation(
  List<DriveOperationRecord> pending,
  String operationId,
) {
  final next = [...pending];
  final idx = next.indexWhere((op) => op.operationId == operationId);
  if (idx >= 0) next.removeAt(idx);
  return next;
}

int? driveRevisionNumber(String? raw) {
  if (raw == null) return null;
  final direct = int.tryParse(raw);
  if (direct != null) return direct;
  final match = RegExp(r'(\d+)$').firstMatch(raw);
  return match == null ? null : int.tryParse(match.group(1)!);
}

/// A dirty path whose remote revision moved is an explicit conflict —
/// NEVER overwritten automatically (AC4).
DrivePullRaceConflict? drivePullRaceConflict(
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

bool driveIsUnchangedRemoteUpdate(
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

void checkDriveIdentity(DriveMountScope scope, CloudIdentity identity) {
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

void checkDriveCollision(DriveWorkspaceSnapshot snapshot, DrivePath path) {
  for (final entry in snapshot.files.entries) {
    if (entry.key != path.absolute &&
        entry.value.collisionKey == path.collisionKey) {
      throw FormatException('Unicode/case path collision: ${path.absolute}');
    }
  }
}
