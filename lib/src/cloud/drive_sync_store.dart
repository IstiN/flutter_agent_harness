import 'dart:convert';
import 'dart:typed_data';

import 'drive_contract.dart';

/// Durable self-contained mutation. Bytes are stored with the operation so a
/// later local edit cannot change the payload retried under the same key.
final class DriveOperationRecord {
  const DriveOperationRecord({
    required this.operationId,
    required this.path,
    required this.bytes,
    required this.sha256,
    required this.fingerprint,
    required this.baseRevision,
    required this.localRevision,
    required this.authGeneration,
    required this.createdAt,
    this.delete = false,
    this.appendOffset,
    this.payloadSha256,
  });

  final String operationId;
  final DrivePath path;

  /// The upload payload. For a full-content operation this is the whole
  /// file; for an append-only suffix operation ([appendOffset] != null) it
  /// is ONLY the appended tail — a 17MB session JSONL must never round-trip
  /// through the durable outbox (base64 + sha256 on every store load froze
  /// the web UI for tens of seconds per append).
  final Uint8List bytes;

  /// Hash of the FULL local content (the post-append file) — what the
  /// snapshot's `localSha256` and the identical-content check compare.
  final String sha256;
  final String fingerprint;
  final String? baseRevision;
  final int localRevision;
  final int authGeneration;
  final DateTime createdAt;
  final bool delete;

  /// Byte offset where [bytes] starts in the full content; null for a
  /// full-content payload.
  final int? appendOffset;

  /// Hash of [bytes] itself when it is a suffix ([appendOffset] != null);
  /// null otherwise (then [sha256] is the payload hash too).
  final String? payloadSha256;

  DriveOperationRecord rebase(String? revision) => DriveOperationRecord(
    operationId: operationId,
    path: path,
    bytes: bytes,
    sha256: sha256,
    fingerprint: fingerprint,
    baseRevision: revision,
    localRevision: localRevision,
    authGeneration: authGeneration,
    createdAt: createdAt,
    delete: delete,
    appendOffset: appendOffset,
    payloadSha256: payloadSha256,
  );

  /// gh-2618 AC8: same-account re-authentication re-fences the queued
  /// operation onto the new auth generation (the payload and idempotency
  /// key stay identical).
  DriveOperationRecord refence(int authGeneration) => DriveOperationRecord(
    operationId: operationId,
    path: path,
    bytes: bytes,
    sha256: sha256,
    fingerprint: fingerprint,
    baseRevision: baseRevision,
    localRevision: localRevision,
    authGeneration: authGeneration,
    createdAt: createdAt,
    delete: delete,
    appendOffset: appendOffset,
    payloadSha256: payloadSha256,
  );

  Map<String, Object?> toJson({
    bool base64EncodeBytes = true,
    bool includeBytes = true,
  }) => {
    'operationId': operationId,
    'path': path.absolute,
    if (!includeBytes) 'bytesOmitted': true,
    if (includeBytes) 'bytes': base64EncodeBytes ? base64Encode(bytes) : bytes,
    'sha256': sha256,
    'fingerprint': fingerprint,
    'baseRevision': baseRevision,
    'localRevision': localRevision,
    'authGeneration': authGeneration,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'delete': delete,
    if (appendOffset != null) 'appendOffset': appendOffset,
    if (payloadSha256 != null) 'payloadSha256': payloadSha256,
  };

  factory DriveOperationRecord.fromJson(Map<String, Object?> json) {
    final path = DrivePath.parse(json['path']! as String);
    final encodedBytes = json['bytes'];
    final bytesOmitted = json['bytesOmitted'] == true;
    if (!bytesOmitted && encodedBytes is! String) {
      throw FormatException(
        'pending drive operation bytes must be base64 text; '
        'fields=${json.map((key, value) => MapEntry(key, value.runtimeType))}',
      );
    }
    final sha = json['sha256']! as String;
    final appendOffset = (json['appendOffset'] as num?)?.toInt();
    final payloadSha256 = json['payloadSha256'] as String?;
    final Uint8List bytes;
    if (bytesOmitted) {
      // Host metadata snapshots omit pending payloads. The worker already
      // verified them when the record was stored; re-decoding and hashing
      // multi-megabyte tails on every drive.snapshot RPC burned the UI
      // isolate while the app was idle.
      bytes = Uint8List(0);
    } else {
      bytes = Uint8List.fromList(base64Decode(encodedBytes! as String));
      // A suffix operation's bytes are the tail, not the full content — the
      // integrity check covers the payload it actually stores.
      final expected = appendOffset == null ? sha : (payloadSha256 ?? sha);
      if (cryptoSha256(bytes) != expected) {
        throw const FormatException('pending drive operation hash mismatch');
      }
    }
    return DriveOperationRecord(
      operationId: json['operationId']! as String,
      path: path,
      bytes: bytes,
      sha256: sha,
      fingerprint: json['fingerprint']! as String,
      baseRevision: json['baseRevision'] as String?,
      localRevision: json['localRevision']! as int,
      authGeneration: json['authGeneration']! as int,
      createdAt: DateTime.parse(json['createdAt']! as String).toUtc(),
      delete: json['delete']! as bool,
      appendOffset: appendOffset,
      payloadSha256: payloadSha256,
    );
  }
}

final class DriveFileState {
  const DriveFileState({
    required this.collisionKey,
    required this.localRevision,
    this.localSha256,
    this.remoteRevision,
    this.remoteSha256,
    this.status = DriveSyncStatus.localOnly,
    this.dirty = false,
    this.providerDetails,
    this.autoResolution,
    this.retryAt,
    this.lastSyncedAt,
    this.contentLocal = true,
    this.size,
    this.modifiedAt,
    this.remoteSize,
    this.mime,
    this.lastHydratedAt,
    this.isDirectory = false,
  });

  final String collisionKey;
  final int localRevision;
  final String? localSha256;
  final String? remoteRevision;
  final String? remoteSha256;
  final DriveSyncStatus status;
  final bool dirty;
  final String? providerDetails;

  /// Non-modal outcome of automatic conflict handling (merged/backed up).
  /// Optional in the persisted schema so legacy snapshots decode unchanged.
  final String? autoResolution;
  final DateTime? retryAt;
  final DateTime? lastSyncedAt;

  /// gh-2618 lazy mode: false for placeholders — the cloud entry is known,
  /// the bytes are not local. Legacy snapshots decode as `true`.
  final bool contentLocal;

  /// Cloud/local content size in bytes (placeholder metadata or the last
  /// known local size). Null when unknown.
  final int? size;

  /// Cloud modification timestamp for placeholders.
  final DateTime? modifiedAt;

  /// Last uploaded remote size (bytes) — lazy append computes the suffix
  /// start from it; null for legacy rows (append falls back to full upload).
  final int? remoteSize;

  /// Cloud media type for placeholders.
  final String? mime;

  /// LRU stamp: last time local content was written (hydrate or captured
  /// upload). Eviction is ordered by it and only considers hydrated entries.
  final DateTime? lastHydratedAt;

  /// gh-2631 R5.3: true when the row mirrors a remote DIRECTORY. Directory
  /// placeholders are metadata rows (`contentLocal=false`, size 0) the
  /// Files listing presents as folders — never downloaded, never hydrated,
  /// never evicted. Legacy snapshots decode as false.
  final bool isDirectory;

  /// True when the entry can return to placeholder state under cache
  /// pressure (gh-2618 I3): synced, not dirty, bytes on the device.
  bool get evictable =>
      status == DriveSyncStatus.synced &&
      !dirty &&
      contentLocal &&
      lastHydratedAt != null;

  DriveFileState copyWith({
    int? localRevision,
    String? localSha256,
    String? remoteRevision,
    bool clearRemoteRevision = false,
    String? remoteSha256,
    bool clearRemoteSha256 = false,
    DriveSyncStatus? status,
    bool? dirty,
    String? providerDetails,
    String? autoResolution,
    bool clearAutoResolution = false,
    DateTime? retryAt,
    bool clearRetryAt = false,
    DateTime? lastSyncedAt,
    bool? contentLocal,
    int? size,
    DateTime? modifiedAt,
    int? remoteSize,
    String? mime,
    DateTime? lastHydratedAt,
    bool? isDirectory,
  }) => DriveFileState(
    collisionKey: collisionKey,
    localRevision: localRevision ?? this.localRevision,
    localSha256: localSha256 ?? this.localSha256,
    remoteRevision: clearRemoteRevision
        ? null
        : (remoteRevision ?? this.remoteRevision),
    remoteSha256: clearRemoteSha256
        ? null
        : (remoteSha256 ?? this.remoteSha256),
    status: status ?? this.status,
    dirty: dirty ?? this.dirty,
    providerDetails: providerDetails ?? this.providerDetails,
    autoResolution: clearAutoResolution
        ? null
        : (autoResolution ?? this.autoResolution),
    retryAt: clearRetryAt ? null : (retryAt ?? this.retryAt),
    lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
    contentLocal: contentLocal ?? this.contentLocal,
    size: size ?? this.size,
    modifiedAt: modifiedAt ?? this.modifiedAt,
    remoteSize: remoteSize ?? this.remoteSize,
    mime: mime ?? this.mime,
    lastHydratedAt: lastHydratedAt ?? this.lastHydratedAt,
    isDirectory: isDirectory ?? this.isDirectory,
  );

  Map<String, Object?> toJson() => {
    'collisionKey': collisionKey,
    'localRevision': localRevision,
    'localSha256': localSha256,
    'remoteRevision': remoteRevision,
    'remoteSha256': remoteSha256,
    'status': status.name,
    'dirty': dirty,
    'providerDetails': providerDetails,
    'autoResolution': autoResolution,
    'retryAt': retryAt?.toUtc().toIso8601String(),
    'lastSyncedAt': lastSyncedAt?.toUtc().toIso8601String(),
    'contentLocal': contentLocal,
    'size': size,
    'modifiedAt': modifiedAt?.toUtc().toIso8601String(),
    'remoteSize': remoteSize,
    'mime': mime,
    'lastHydratedAt': lastHydratedAt?.toUtc().toIso8601String(),
    'isDirectory': isDirectory,
  };

  factory DriveFileState.fromJson(Map<String, Object?> json) => DriveFileState(
    collisionKey: json['collisionKey']! as String,
    localRevision: json['localRevision']! as int,
    localSha256: json['localSha256'] as String?,
    remoteRevision: json['remoteRevision'] as String?,
    remoteSha256: json['remoteSha256'] as String?,
    status: DriveSyncStatus.values.byName(json['status']! as String),
    dirty: json['dirty']! as bool,
    providerDetails: json['providerDetails'] as String?,
    autoResolution: json['autoResolution'] as String?,
    retryAt: json['retryAt'] is String
        ? DateTime.parse(json['retryAt']! as String).toUtc()
        : null,
    lastSyncedAt: json['lastSyncedAt'] is String
        ? DateTime.parse(json['lastSyncedAt']! as String).toUtc()
        : null,
    contentLocal: (json['contentLocal'] as bool?) ?? true,
    size: json['size'] as int?,
    modifiedAt: json['modifiedAt'] is String
        ? DateTime.parse(json['modifiedAt']! as String).toUtc()
        : null,
    remoteSize: json['remoteSize'] as int?,
    mime: json['mime'] as String?,
    // Legacy (pre-lazy) snapshots decode contentLocal=true with no
    // lastHydratedAt — without a backfill the evictable getter (which
    // requires it) would make every pre-upgrade row permanently
    // non-evictable. The last sync is the best known hydration proxy
    // (thread PRRT_…384L).
    lastHydratedAt: json['lastHydratedAt'] is String
        ? DateTime.parse(json['lastHydratedAt']! as String).toUtc()
        : (json['lastSyncedAt'] is String
              ? DateTime.parse(json['lastSyncedAt']! as String).toUtc()
              : null),
    isDirectory: (json['isDirectory'] as bool?) ?? false,
  );
}

/// Atomic browser-store envelope. [storageRevision] is the CAS version,
/// incremented by the store on every successful write.
final class DriveWorkspaceSnapshot {
  const DriveWorkspaceSnapshot({
    required this.scopeKey,
    required this.storageRevision,
    required this.nextLocalRevision,
    required this.files,
    required this.pending,
    this.cursor,
  });

  factory DriveWorkspaceSnapshot.empty(String scopeKey) =>
      DriveWorkspaceSnapshot(
        scopeKey: scopeKey,
        storageRevision: 0,
        nextLocalRevision: 1,
        files: const {},
        pending: const [],
      );

  static const schemaVersion = 1;

  final String scopeKey;
  final int storageRevision;
  final int nextLocalRevision;
  final Map<String, DriveFileState> files;
  final List<DriveOperationRecord> pending;
  final String? cursor;

  DriveWorkspaceSnapshot copyWith({
    int? storageRevision,
    int? nextLocalRevision,
    Map<String, DriveFileState>? files,
    List<DriveOperationRecord>? pending,
    String? cursor,
  }) => DriveWorkspaceSnapshot(
    scopeKey: scopeKey,
    storageRevision: storageRevision ?? this.storageRevision,
    nextLocalRevision: nextLocalRevision ?? this.nextLocalRevision,
    files: files ?? this.files,
    pending: pending ?? this.pending,
    cursor: cursor ?? this.cursor,
  );

  Map<String, Object?> payloadJson({
    bool base64EncodeBytes = true,
    bool includePendingBytes = true,
  }) => {
    'schemaVersion': schemaVersion,
    'scopeKey': scopeKey,
    'nextLocalRevision': nextLocalRevision,
    'files': {
      for (final entry in files.entries) entry.key: entry.value.toJson(),
    },
    'pending': pending
        .map(
          (operation) => operation.toJson(
            base64EncodeBytes: base64EncodeBytes,
            includeBytes: includePendingBytes,
          ),
        )
        .toList(),
    'cursor': cursor,
  };

  factory DriveWorkspaceSnapshot.fromPayload(
    Map<String, Object?> json, {
    required int storageRevision,
  }) {
    if (json['schemaVersion'] != schemaVersion) {
      throw const FormatException('unsupported drive snapshot schema');
    }
    final files = <String, DriveFileState>{};
    final rawFiles = json['files']! as Map;
    for (final entry in rawFiles.entries) {
      files[entry.key as String] = DriveFileState.fromJson(
        (entry.value as Map).cast<String, Object?>(),
      );
    }
    return DriveWorkspaceSnapshot(
      scopeKey: json['scopeKey']! as String,
      storageRevision: storageRevision,
      nextLocalRevision: json['nextLocalRevision']! as int,
      files: files,
      pending: (json['pending']! as List)
          .map(
            (raw) => DriveOperationRecord.fromJson(
              (raw as Map).cast<String, Object?>(),
            ),
          )
          .toList(),
      cursor: json['cursor'] as String?,
    );
  }
}

final class DriveStoreConcurrencyException implements Exception {
  const DriveStoreConcurrencyException(this.scopeKey);
  final String scopeKey;
}

abstract interface class DriveSyncStore {
  Future<DriveWorkspaceSnapshot> load(String scopeKey);

  /// Atomically compares [expectedStorageRevision] and persists the payload.
  /// Implementations must clone bytes/maps so callers cannot mutate history.
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  });
}

final class MemoryDriveSyncStore implements DriveSyncStore {
  final Map<String, Map<String, Object?>> _records = {};

  @override
  Future<DriveWorkspaceSnapshot> load(String scopeKey) async {
    final record = _records[scopeKey];
    if (record == null) return DriveWorkspaceSnapshot.empty(scopeKey);
    final revision = record['storageRevision']! as int;
    final payload = (record['payload']! as Map).cast<String, Object?>();
    return DriveWorkspaceSnapshot.fromPayload(
      _clone(payload),
      storageRevision: revision,
    );
  }

  @override
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) async {
    final current =
        _records[snapshot.scopeKey]?['storageRevision'] as int? ?? 0;
    if (current != expectedStorageRevision ||
        snapshot.storageRevision != expectedStorageRevision) {
      throw DriveStoreConcurrencyException(snapshot.scopeKey);
    }
    final revision = expectedStorageRevision + 1;
    final payload = _clone(snapshot.payloadJson());
    _records[snapshot.scopeKey] = {
      'storageRevision': revision,
      'payload': payload,
    };
    return DriveWorkspaceSnapshot.fromPayload(
      _clone(payload),
      storageRevision: revision,
    );
  }

  static Map<String, Object?> _clone(Map<String, Object?> value) =>
      (jsonDecode(jsonEncode(value)) as Map).cast<String, Object?>();
}
