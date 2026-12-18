/// A session lease backed by the cloud drive.
///
/// Web cannot rename atomically, so `FileSessionLeaseStore` cannot enforce
/// ownership there and the app drove sessions «WITHOUT ownership
/// enforcement» — two devices could write one session. This store uses the
/// platform's own compare-and-set instead: the claim is a drive FILE created
/// with create-if-absent (the platform answers 409 when it already exists —
/// someone else holds it), refreshed by revision, released by delete.
///
/// Fail-open by construction: ANY provider error (offline, signed out, a
/// path the drive rejects) resolves to `LeaseUnenforced`, exactly how the
/// app behaves today. Only a successfully read, LIVE, FOREIGN lease blocks
/// the drive — a broken lease must never lock the user out of their own
/// session.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

final class DriveSessionLeaseStore implements SessionLeaseStore {
  /// Creates the store over [provider].
  DriveSessionLeaseStore({
    required RemoteDriveProvider? Function() provider,
    DateTime Function()? now,
    // A dead device may hold a session for up to a minute; the previous 15s
    // window forced a 5s heartbeat, and every beat is a create+upload pair
    // on the wire (owner's HAR: 3289 lease uploads in 10 hours — the
    // background load that made sync «тормозить»).
    this.staleAfter = const Duration(seconds: 45),
  }) : _providerOf = provider,
       _now = now ?? DateTime.now;

  /// Late-bound: the drive registration lands AFTER the session manager is
  /// constructed, so the provider is resolved per call (null while the
  /// extension has not registered — every method then fails open).
  final RemoteDriveProvider? Function() _providerOf;

  /// Claims created by this process, keyed by normalized lease path. Several
  /// sessions may stream concurrently in one manager (and the web store is a
  /// singleton), so a single cached claim would release/refresh the wrong
  /// session.
  final Map<String, _DriveLeaseClaim> _claims = {};
  final DateTime Function() _now;

  /// How old a heartbeat may be before its owner counts as dead.
  final Duration staleAfter;

  /// The claim path for [sessionFilePath]: the session's own path plus
  /// `.lease.json`, in the drive namespace (a leading `/drive` segment is
  /// the mount's backing form and is dropped — the extension addresses the
  /// namespace root).
  static String leasePathFor(String sessionFilePath) {
    var path = sessionFilePath;
    if (!path.startsWith('/')) path = '/$path';
    if (path == '/drive') path = '/';
    if (path.startsWith('/drive/')) path = path.substring('/drive'.length);
    // Idempotent: the driver hands `heartbeat`/`release` the SIDECAR path
    // it kept from `sidecarPath` (the file store survives that because its
    // sidecar name no longer ends in `.jsonl`); appending again would
    // target `<session>.lease.json.lease.json` and silently never refresh
    // or release the real claim.
    if (path.endsWith('.lease.json')) return path;
    return '$path.lease.json';
  }

  @override
  String sidecarPath(String sessionFilePath) => leasePathFor(sessionFilePath);

  static String _parentOf(String path) {
    final slash = path.lastIndexOf('/');
    return slash <= 0 ? '/' : path.substring(0, slash);
  }

  RemoteDriveProvider get _provider {
    final provider = _providerOf();
    if (provider == null) throw StateError('drive registration not ready');
    return provider;
  }

  Future<DriveItemMeta?> _find(String leasePath) async {
    final items = await listDrivePages(
      (offset, pageSize) =>
          _provider.list(_parentOf(leasePath), limit: pageSize, offset: offset),
      requireHasMore: true,
    );
    for (final item in items) {
      if (!item.isFolder && item.path == leasePath) return item;
    }
    return null;
  }

  Future<SessionLease?> _read(DriveItemMeta item) async {
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in _provider.download(
      item.id,
      revision: item.revision,
    )) {
      buffer.add(chunk);
    }
    final decoded = jsonDecode(utf8.decode(buffer.takeBytes()));
    if (decoded is! Map) return null;
    return SessionLease.fromJson(decoded.cast<String, dynamic>());
  }

  SessionLease _renewed(SessionLease lease) => SessionLease(
    host: lease.host,
    sessionId: lease.sessionId,
    pid: lease.pid,
    bootId: lease.bootId,
    heartbeatAt: _now().toUtc().toIso8601String(),
    acquiredAt: lease.acquiredAt,
    sessionName: lease.sessionName,
  );

  bool _isLive(SessionLease lease, DriveItemMeta item) {
    final beat = DateTime.tryParse(lease.heartbeatAt)?.toUtc();
    final modified = item.modifiedAt?.toUtc();
    DateTime? lastBeat;
    for (final candidate in [beat, modified]) {
      if (candidate != null &&
          (lastBeat == null || candidate.isAfter(lastBeat))) {
        lastBeat = candidate;
      }
    }
    if (lastBeat == null) return false;
    return _now().toUtc().difference(lastBeat) <= staleAfter;
  }

  Future<DriveItemMeta> _write(
    String path,
    SessionLease lease, {
    String? baseRevision,
  }) async {
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(lease.toJson())));
    final digest = cryptoSha256(bytes);
    final handle = await _provider.openUpload(
      DriveUploadIntent(
        path: path,
        size: bytes.length,
        sha256: digest,
        operationId: 'lease-${digest.substring(0, 24)}',
        baseRevision: baseRevision,
      ),
    );
    try {
      return await handle.upload(Stream<List<int>>.value(bytes));
    } on Object {
      // Match JsrDriveSyncProvider: a failed commit must not leave an open
      // upload session behind, and an abort failure must not hide its cause.
      try {
        await handle.abort();
      } on Object {
        // Best effort: the upload failure is the informative one.
      }
      rethrow;
    }
  }

  @override
  Future<LeaseInspect> inspect(String sessionFilePath) async {
    try {
      final item = await _find(leasePathFor(sessionFilePath));
      if (item == null) return LeaseInspect.free();
      final lease = await _read(item);
      // E4: a claim we cannot decode is no claim.
      if (lease == null) return LeaseInspect.free();
      return _isLive(lease, item)
          ? LeaseInspect.live(lease)
          : LeaseInspect.expired(lease);
    } on Object {
      // E4: a claim we cannot read is no claim.
      return LeaseInspect.free();
    }
  }

  @override
  Future<LeaseAcquire> acquire({
    required String sessionFilePath,
    required String sessionId,
    required String host,
    required String bootId,
    required int pid,
    String? sessionName,
  }) async {
    final stamp = _now().toUtc().toIso8601String();
    final claim = SessionLease(
      host: host,
      sessionId: sessionId,
      pid: pid,
      bootId: bootId,
      heartbeatAt: stamp,
      acquiredAt: stamp,
      sessionName: sessionName,
    );
    try {
      final path = leasePathFor(sessionFilePath);
      DrivePaths.validate(path);
      for (var attempt = 0; attempt < 2; attempt++) {
        final item = await _find(path);
        if (item != null) {
          final lease = await _foreignLiveLease(item, bootId, path);
          if (lease != null) return LeaseBlocked(lease);
          // Ours, or stale: drop it and claim with create-if-absent. A
          // delete that loses the race means someone else just acted on
          // the claim — look again instead of claiming blind.
          try {
            await _provider.delete(item.id, baseRevision: item.revision);
          } on Object {
            continue;
          }
        }
        try {
          final meta = await _write(path, claim);
          _claims[path] = _DriveLeaseClaim(meta, claim);
          return LeaseAcquired(claim);
        } on DriveTransientError {
          // A retryable upload failure (notably HTTP 409 upload_in_progress)
          // must not immediately open a second upload in this acquire call.
          // The manager owns the serialized, backed-off retry instead.
          return LeaseUnenforced(claim);
        } on Object {
          // Someone claimed it between our read and our create.
          final rival = await _find(path);
          final lease = await _foreignLiveLease(rival, bootId, path);
          if (lease != null) return LeaseBlocked(lease);
        }
      }
      return LeaseUnenforced(claim);
    } on Object {
      return LeaseUnenforced(claim);
    }
  }

  Future<SessionLease?> _foreignLiveLease(
    DriveItemMeta? item,
    String bootId,
    String path,
  ) async {
    if (item == null) return null;
    final lease = await _read(item);
    if (lease == null || !_isLive(lease, item)) return null;
    if (lease.bootId == bootId) {
      // A duplicated browser tab inherits the same sessionStorage bootId
      // but has its own empty in-memory claim table. Only a live claim that
      // THIS store context actually wrote may shortcut; a copied bootId
      // must stay blocked until the claim goes stale.
      final own = _claims[path];
      if (own != null && own.meta.id == item.id) return null;
      return lease;
    }
    return lease;
  }

  Future<_DriveLeaseClaim> _refresh(
    String path,
    SessionLease lease,
    DriveItemMeta item,
  ) async {
    final previousModified = item.modifiedAt?.toUtc();
    try {
      final touched = await _provider.rename(
        item.id,
        path,
        ifMatch: item.revision,
      );
      final modified = touched.modifiedAt?.toUtc();
      // A same-path rename is a metadata touch only when the server proves
      // it by advancing modifiedAt. Older/no-op providers fall through to
      // the content write rather than silently letting the lease expire.
      if (previousModified != null &&
          modified != null &&
          modified.isAfter(previousModified)) {
        return _DriveLeaseClaim(touched, lease);
      }
    } on Object {
      // Rename is an optional capability here; retain the upload fallback.
    }
    final renewed = _renewed(lease);
    final meta = await _write(path, renewed, baseRevision: item.revision);
    return _DriveLeaseClaim(meta, renewed);
  }

  @override
  Future<LeaseBeat> heartbeat(String sessionFilePath, String bootId) async {
    final path = leasePathFor(sessionFilePath);
    final cached = _claims[path];
    if (cached != null) {
      // The path is the cache key; re-check bootId before using the fast
      // path so one session can never refresh another session's claim.
      if (cached.lease.bootId != bootId) return LeaseBeatLost(cached.lease);
      try {
        _claims[path] = await _refresh(path, cached.lease, cached.meta);
        return const LeaseBeatRenewed();
      } on Object {
        _claims.remove(path);
      }
    }
    try {
      final item = await _find(path);
      if (item == null) return const LeaseBeatRenewed();
      final lease = await _read(item);
      if (lease == null) return const LeaseBeatRenewed();
      if (lease.bootId != bootId) return LeaseBeatLost(lease);
      _claims[path] = await _refresh(path, lease, item);
      return const LeaseBeatRenewed();
    } on Object catch (error) {
      return LeaseBeatIoFailed(
        FileError(FileErrorCode.unknown, 'drive lease heartbeat: $error'),
      );
    }
  }

  @override
  Future<void> release(String sessionFilePath, String bootId) async {
    final path = leasePathFor(sessionFilePath);
    final cached = _claims[path];
    if (cached != null) {
      // Never delete another boot's claim through the cached fast path.
      if (cached.lease.bootId != bootId) return;
      try {
        await _provider.delete(
          cached.meta.id,
          baseRevision: cached.meta.revision,
        );
        _claims.remove(path);
        return;
      } on Object {
        _claims.remove(path);
      }
    }
    try {
      final item = await _find(path);
      if (item == null) return;
      final lease = await _read(item);
      // Never delete a claim that is not ours.
      if (lease != null && lease.bootId != bootId) return;
      await _provider.delete(item.id, baseRevision: item.revision);
    } on Object {
      // Best effort: a claim we cannot delete expires by staleness.
    }
  }
}

final class _DriveLeaseClaim {
  const _DriveLeaseClaim(this.meta, this.lease);

  final DriveItemMeta meta;
  final SessionLease lease;
}
