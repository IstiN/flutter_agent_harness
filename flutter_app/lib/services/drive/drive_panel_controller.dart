// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// Local-first state of one drive panel entry (gh-2573): the UI never
/// claims "saved to cloud" before the server committed.
enum DriveEntrySyncState {
  /// Known only locally — staged offline or just added, not yet committed.
  unsynced,

  /// An outbox operation is in flight.
  syncing,

  /// Server-committed; [baseRevision] matches the backend.
  synced,

  /// Stale base revision — BOTH versions are retained (the local bytes and
  /// the remote revision), never silent last-write-wins.
  conflict,

  /// Last operation failed non-transiently (invalid response, too large…).
  error,
}

/// One row of the drive panel.
@immutable
final class DrivePanelEntry {
  const DrivePanelEntry({
    required this.path,
    required this.name,
    required this.isFolder,
    required this.state,
    this.id,
    this.size = 0,
    this.baseRevision,
    this.localBytes,
    this.conflictRemoteRevision,
    this.errorKind,
  });

  final String path;
  final String name;
  final bool isFolder;

  /// Backend item id; null while the entry is local-only (unsynced).
  final String? id;
  final int size;
  final DriveEntrySyncState state;

  /// The revision the local content corresponds to (last synced base).
  final String? baseRevision;

  /// Local bytes awaiting commit (unsynced/conflict local copy).
  final Uint8List? localBytes;

  /// The server's current revision in a conflict (the OTHER version).
  final String? conflictRemoteRevision;

  /// Typed error discriminator for [DriveEntrySyncState.error].
  final String? errorKind;

  DrivePanelEntry withState(
    DriveEntrySyncState state, {
    String? id,
    int? size,
    String? baseRevision,
    Uint8List? localBytes,
    String? conflictRemoteRevision,
    String? errorKind,
  }) => DrivePanelEntry(
    path: path,
    name: name,
    isFolder: isFolder,
    state: state,
    id: id ?? this.id,
    size: size ?? this.size,
    baseRevision: baseRevision ?? this.baseRevision,
    localBytes: localBytes ?? this.localBytes,
    conflictRemoteRevision: conflictRemoteRevision,
    errorKind: errorKind,
  );
}

/// One queued outbox operation. [operationId] is stable across replays —
/// the backend deduplicates it, so a flaky transport never duplicates
/// bytes (AC3).
@immutable
final class DriveOutboxOp {
  const DriveOutboxOp({
    required this.operationId,
    required this.kind,
    required this.path,
    this.bytes,
    this.baseRevision,
  });

  final String operationId;
  final DriveOutboxKind kind;
  final String path;
  final Uint8List? bytes;
  final String? baseRevision;
}

enum DriveOutboxKind { upload, delete }

/// Local-first controller behind the drive panel UI slot (gh-2573).
///
/// Writes land in the local cache (this controller's entries) + a FIFO
/// outbox first, then replay through the provider when online — offline
/// work survives reconnects in order, duplicate replays deduplicate by
/// operation id, conflicts keep both versions. Sync states are truthful:
/// `synced` only after the server committed.
final class DrivePanelController extends ChangeNotifier {
  DrivePanelController({required this._provider});

  RemoteDriveProvider get provider => _provider;
  final RemoteDriveProvider _provider;

  final List<DrivePanelEntry> _entries = [];
  final List<DriveOutboxOp> _outbox = [];
  DriveQuota? _quota;
  bool _loading = false;
  bool _offline = false;
  bool _unauthenticated = false;
  bool _quotaExceeded = false;
  bool _flushing = false;
  bool _disposed = false;

  /// Server-reported quota; null until the first successful fetch.
  DriveQuota? get quota => _quota;

  /// True after a quotaExceeded surfaced (quota bar + 402-style state).
  bool get quotaExceeded => _quotaExceeded;

  /// True after the backend was unreachable (offline-state UI + retry).
  bool get offline => _offline;

  /// True after the session token expired (re-login prompt; local data
  /// untouched).
  bool get unauthenticated => _unauthenticated;

  bool get loading => _loading;

  /// True while the outbox is replaying (sync chips in-flight).
  bool get flushing => _flushing;

  /// True while any entry is queued locally (unsynced chip on the panel).
  bool get hasPendingWrites => _outbox.isNotEmpty;

  List<DrivePanelEntry> get entries => List.unmodifiable(_entries);

  /// Entries under [folder] (non-recursive) in panel order.
  List<DrivePanelEntry> entriesUnder(String folder) => _entries
      .where(
        (entry) =>
            entry.path != folder &&
            (folder == '/'
                ? entry.path.startsWith('/')
                : entry.path.startsWith('$folder/')),
      )
      .where((entry) {
        final rest = entry.path.substring(folder == '/' ? 0 : folder.length);
        return !rest.substring(1).contains('/');
      })
      .toList();

  DriveOutboxOp? peekOutbox() => _outbox.isEmpty ? null : _outbox.first;

  // ── reads ──

  Future<void> refresh() async {
    if (_disposed) return;
    _loading = true;
    _notify();
    try {
      final page = await _provider.list('/', recursive: true, limit: 500);
      _mergeServerPage(page);
      _offline = false;
      _unauthenticated = false;
      unawaited(_refreshQuota());
    } on DriveTransientError {
      _offline = true;
    } on DriveUnauthenticatedError {
      _unauthenticated = true;
    } finally {
      _loading = false;
      _notify();
    }
  }

  Future<void> _refreshQuota() async {
    try {
      _quota = await _provider.quota();
    } on DriveQuotaExceededError catch (error) {
      _quota = DriveQuota(used: error.used, limit: error.limit);
      _quotaExceeded = true;
    } on DriveProviderError {
      // quota display is best-effort; the panel state stays authoritative
    }
    _notify();
  }

  void _mergeServerPage(DriveListResult page) {
    final remoteById = {for (final item in page.items) item.path: item};
    final merged = <DrivePanelEntry>[];
    for (final entry in _entries) {
      if (entry.state == DriveEntrySyncState.unsynced ||
          entry.state == DriveEntrySyncState.conflict) {
        // local-first rows outrank the server listing until resolved
        merged.add(entry);
        continue;
      }
      final remote = remoteById.remove(entry.path);
      if (remote == null) {
        if (entry.state == DriveEntrySyncState.syncing) {
          merged.add(entry);
        }
        // vanished remotely and not ours-pending: drop the row
        continue;
      }
      merged.add(
        DrivePanelEntry(
          path: remote.path,
          name: remote.name,
          isFolder: remote.isFolder,
          id: remote.id,
          size: remote.size,
          state: DriveEntrySyncState.synced,
          baseRevision: remote.revision,
        ),
      );
    }
    for (final remote in remoteById.values) {
      merged.add(
        DrivePanelEntry(
          path: remote.path,
          name: remote.name,
          isFolder: remote.isFolder,
          id: remote.id,
          size: remote.size,
          state: DriveEntrySyncState.synced,
          baseRevision: remote.revision,
        ),
      );
    }
    merged.sort((a, b) => a.path.compareTo(b.path));
    _entries
      ..clear()
      ..addAll(merged);
  }

  // ── local-first writes ──

  /// Stages [bytes] at [path] locally and queues the upload (offline-safe).
  /// Returns immediately after the local commit; the server sees it when
  /// the outbox replays.
  void stageUpload(String path, Uint8List bytes) {
    DrivePaths.validate(path);
    // staging over an existing entry keeps its baseRevision — the conflict
    // guard for the replayed upload
    final existingBase = _entries
        .where((entry) => entry.path == path)
        .map((entry) => entry.baseRevision)
        .firstOrNull;
    _upsertLocal(
      DrivePanelEntry(
        path: path,
        name: path.substring(path.lastIndexOf('/') + 1),
        isFolder: false,
        state: DriveEntrySyncState.unsynced,
        id: _entries
            .where((entry) => entry.path == path)
            .map((entry) => entry.id)
            .firstOrNull,
        size: bytes.length,
        localBytes: bytes,
        baseRevision: existingBase,
      ),
    );
    _outbox.add(
      DriveOutboxOp(
        operationId: _nextOperationId(path),
        kind: DriveOutboxKind.upload,
        path: path,
        bytes: bytes,
        baseRevision: existingBase,
      ),
    );
    _notify();
    unawaited(flush());
  }

  /// Queues a local-first delete of an existing entry.
  void stageDelete(DrivePanelEntry entry) {
    if (entry.id == null) return;
    _outbox.add(
      DriveOutboxOp(
        operationId: _nextOperationId('del-${entry.path}'),
        kind: DriveOutboxKind.delete,
        path: entry.path,
        baseRevision: entry.baseRevision,
      ),
    );
    _notify();
    unawaited(flush());
  }

  String _nextOperationId(String tag) {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    return 'op-${base64Url.encode(utf8.encode('$tag:$stamp'))}'.replaceAll(
      '=',
      '',
    );
  }

  void _upsertLocal(DrivePanelEntry entry) {
    final index = _entries.indexWhere(
      (existing) => existing.path == entry.path,
    );
    if (index < 0) {
      _entries.add(entry);
    } else {
      _entries[index] = entry;
    }
    _entries.sort((a, b) => a.path.compareTo(b.path));
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ── outbox replay (AC3) ──

  /// Replays the outbox FIFO against the provider. Stops at the first
  /// transient failure (offline) — queued ops stay for the next flush.
  Future<void> flush() async {
    if (_flushing || _disposed) return;
    _flushing = true;
    _notify();
    try {
      while (_outbox.isNotEmpty) {
        final op = _outbox.first;
        _markOp(op, DriveEntrySyncState.syncing);
        try {
          await _applyOp(op);
          _outbox.removeAt(0);
        } on DriveTransientError {
          _offline = true;
          _markOp(op, DriveEntrySyncState.unsynced);
          break;
        } on DriveConflictError catch (error) {
          _outbox.removeAt(0);
          _markConflict(op, error.currentRevision);
        } on DriveQuotaExceededError catch (error) {
          _outbox.removeAt(0);
          _quotaExceeded = true;
          _quota = DriveQuota(used: error.used, limit: error.limit);
          _markOp(op, DriveEntrySyncState.error, errorKind: 'quotaExceeded');
        } on DriveUnauthenticatedError {
          _unauthenticated = true;
          _markOp(op, DriveEntrySyncState.unsynced);
          break;
        } on DriveProviderError catch (error) {
          _outbox.removeAt(0);
          _markOp(op, DriveEntrySyncState.error, errorKind: '$error');
        }
        _notify();
      }
    } finally {
      _flushing = false;
      _notify();
    }
  }

  Future<void> _applyOp(DriveOutboxOp op) async {
    switch (op.kind) {
      case DriveOutboxKind.upload:
        final bytes = op.bytes!;
        final intent = DriveUploadIntent(
          path: op.path,
          size: bytes.length,
          sha256: sha256.convert(bytes).toString(),
          operationId: op.operationId,
          baseRevision: op.baseRevision,
        );
        final handle = await _provider.openUpload(intent);
        final committed = await handle.upload(Stream.value(bytes));
        _upsertLocal(
          DrivePanelEntry(
            path: committed.path,
            name: committed.name,
            isFolder: committed.isFolder,
            state: DriveEntrySyncState.synced,
            id: committed.id,
            size: committed.size,
            baseRevision: committed.revision,
          ),
        );
      case DriveOutboxKind.delete:
        final entry = _entries.firstWhere((entry) => entry.path == op.path);
        await _provider.delete(entry.id!, baseRevision: op.baseRevision);
        _entries.removeWhere((entry) => entry.path == op.path);
    }
  }

  void _markOp(
    DriveOutboxOp op,
    DriveEntrySyncState state, {
    String? errorKind,
  }) {
    final index = _entries.indexWhere((entry) => entry.path == op.path);
    if (index < 0) return;
    final entry = _entries[index];
    _entries[index] = entry.withState(state, errorKind: errorKind);
  }

  /// Conflict: keep BOTH versions. The row switches to the conflict state
  /// carrying the remote revision; the local bytes stay staged (AC4).
  void _markConflict(DriveOutboxOp op, String currentRevision) {
    final index = _entries.indexWhere((entry) => entry.path == op.path);
    if (index < 0) return;
    final entry = _entries[index];
    _entries[index] = DrivePanelEntry(
      path: entry.path,
      name: entry.name,
      isFolder: entry.isFolder,
      state: DriveEntrySyncState.conflict,
      id: entry.id,
      size: entry.size,
      baseRevision: entry.baseRevision,
      localBytes: entry.localBytes,
      conflictRemoteRevision: currentRevision,
    );
  }

  // ── downloads ──

  /// Fetches the committed bytes for [entry] through the provider. Typed
  /// failures surface as the controller's truthful states (offline /
  /// unauthenticated) and return null — never a crash, never a fake file.
  Future<Uint8List?> downloadFile(DrivePanelEntry entry) async {
    final id = entry.id;
    if (id == null) return entry.localBytes;
    try {
      final builder = BytesBuilder();
      await for (final chunk in _provider.download(id)) {
        builder.add(chunk);
      }
      _offline = false;
      _unauthenticated = false;
      return builder.takeBytes();
    } on DriveTransientError {
      _offline = true;
    } on DriveUnauthenticatedError {
      _unauthenticated = true;
    } on DriveProviderError {
      // not-found / invalid payloads keep the row; nothing to hand the UI
    }
    _notify();
    return null;
  }

  // ── conflict resolution ──

  /// Keep local: re-queue the upload with the server's CURRENT revision as
  /// base (ours wins, remote history keeps its copy via versions).
  void resolveConflictKeepLocal(DrivePanelEntry entry) {
    if (entry.state != DriveEntrySyncState.conflict) return;
    final bytes = entry.localBytes;
    if (bytes == null) return;
    _entries.removeWhere((existing) => existing.path == entry.path);
    _upsertLocal(
      DrivePanelEntry(
        path: entry.path,
        name: entry.name,
        isFolder: false,
        state: DriveEntrySyncState.unsynced,
        id: entry.id,
        size: bytes.length,
        localBytes: bytes,
        baseRevision: entry.conflictRemoteRevision,
      ),
    );
    _outbox.add(
      DriveOutboxOp(
        operationId: _nextOperationId('resolve-${entry.path}'),
        kind: DriveOutboxKind.upload,
        path: entry.path,
        bytes: bytes,
        baseRevision: entry.conflictRemoteRevision,
      ),
    );
    _notify();
    unawaited(flush());
  }

  /// Use remote: drop the local copy, adopt the server's version.
  void resolveConflictUseRemote(DrivePanelEntry entry) {
    if (entry.state != DriveEntrySyncState.conflict) return;
    _entries.removeWhere((existing) => existing.path == entry.path);
    if (entry.conflictRemoteRevision != null) {
      _upsertLocal(
        DrivePanelEntry(
          path: entry.path,
          name: entry.name,
          isFolder: entry.isFolder,
          state: DriveEntrySyncState.synced,
          id: entry.id,
          size: entry.size,
          baseRevision: entry.conflictRemoteRevision,
        ),
      );
    }
    _notify();
    unawaited(refresh());
  }

  /// The offline/retry affordance (E5): clear the offline flag and replay.
  Future<void> retry() async {
    _offline = false;
    _notify();
    await flush();
    await refresh();
  }
}
