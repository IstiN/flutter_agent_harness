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
    this.staleAfter = const Duration(seconds: 60),
  }) : _providerOf = provider,
       _now = now ?? DateTime.now;

  /// Late-bound: the drive registration lands AFTER the session manager is
  /// constructed, so the provider is resolved per call (null while the
  /// extension has not registered — every method then fails open).
  final RemoteDriveProvider? Function() _providerOf;

  /// The claim this process created, so the 5s heartbeat is ONE upload
  /// instead of list+download+upload (three round-trips every five
  /// seconds was visible on a slow link).
  String? _claimId;
  String? _claimRevision;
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
    final page = await _provider.list(_parentOf(leasePath), limit: 200);
    for (final item in page.items) {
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

  SessionLease? _lastLease;

  SessionLease _renewed(SessionLease lease) => SessionLease(
    host: lease.host,
    sessionId: lease.sessionId,
    pid: lease.pid,
    bootId: lease.bootId,
    heartbeatAt: _now().toUtc().toIso8601String(),
    acquiredAt: lease.acquiredAt,
    sessionName: lease.sessionName,
  );

  bool _isLive(SessionLease lease) {
    final beat = DateTime.tryParse(lease.heartbeatAt)?.toUtc();
    if (beat == null) return false;
    return _now().toUtc().difference(beat) <= staleAfter;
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
    final meta = await handle.upload(Stream<List<int>>.value(bytes));
    _claimId = meta.id;
    _claimRevision = meta.revision;
    return meta;
  }

  @override
  Future<LeaseInspect> inspect(String sessionFilePath) async {
    try {
      final item = await _find(leasePathFor(sessionFilePath));
      if (item == null) return LeaseInspect.free();
      final lease = await _read(item);
      // E4: a claim we cannot decode is no claim.
      if (lease == null) return LeaseInspect.free();
      return _isLive(lease)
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
          final lease = await _read(item);
          if (lease != null && lease.bootId != bootId && _isLive(lease)) {
            return LeaseBlocked(lease);
          }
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
          await _write(path, claim);
          _lastLease = claim;
          return LeaseAcquired(claim);
        } on Object {
          // Someone claimed it between our read and our create.
          final rival = await _find(path);
          final lease = rival == null ? null : await _read(rival);
          if (lease != null && lease.bootId != bootId && _isLive(lease)) {
            return LeaseBlocked(lease);
          }
        }
      }
      return LeaseUnenforced(claim);
    } on Object {
      return LeaseUnenforced(claim);
    }
  }

  @override
  Future<LeaseBeat> heartbeat(String sessionFilePath, String bootId) async {
    final path = leasePathFor(sessionFilePath);
    final cachedId = _claimId;
    if (cachedId != null) {
      // Steady state: ONE call. A revision that moved means someone else
      // acted on the claim — fall through to the careful path.
      try {
        final lease = _lastLease;
        if (lease == null) throw StateError('no cached claim');
        final next = _renewed(lease);
        await _write(path, next, baseRevision: _claimRevision);
        _lastLease = next;
        return const LeaseBeatRenewed();
      } on Object {
        _claimId = null;
        _claimRevision = null;
      }
    }
    try {
      final item = await _find(path);
      if (item == null) return const LeaseBeatRenewed();
      final lease = await _read(item);
      if (lease == null) return const LeaseBeatRenewed();
      if (lease.bootId != bootId) return LeaseBeatLost(lease);
      final renewed = _renewed(lease);
      await _write(path, renewed, baseRevision: item.revision);
      _lastLease = renewed;
      return const LeaseBeatRenewed();
    } on Object catch (error) {
      return LeaseBeatIoFailed(
        FileError(FileErrorCode.unknown, 'drive lease heartbeat: $error'),
      );
    }
  }

  @override
  Future<void> release(String sessionFilePath, String bootId) async {
    final cachedId = _claimId;
    if (cachedId != null) {
      try {
        await _provider.delete(cachedId, baseRevision: _claimRevision);
        _claimId = null;
        _claimRevision = null;
        _lastLease = null;
        return;
      } on Object {
        _claimId = null;
        _claimRevision = null;
      }
    }
    try {
      final item = await _find(leasePathFor(sessionFilePath));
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
