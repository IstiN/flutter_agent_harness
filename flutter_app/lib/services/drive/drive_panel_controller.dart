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

  /// Local bytes awaiting commit (unsynced/conflict local copy). Null on a
  /// delete conflict — nothing was staged (the row was synced); the row is
  /// resolvable via the remote copy (keep = drop the delete).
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

/// Local-first controller behind the drive panel UI slot (gh-2573 v4).
///
/// Three planes, all through the injected [LocalDriveStore] (persistent —
/// IndexedDB on web, files on desktop; the memory store is the reference):
///
/// - **metadata**: the tree is served from the store (instant, offline
///   browsing), then delta-synced in the background via
///   `changes(cursor)` when the provider declares `supportsChanges`, else
///   full re-listed with harness-fixed pagination (no page cap can
///   truncate the tree).
/// - **content**: bodies are cached under a budget after download; a cache
///   hit serves offline.
/// - **writes**: land in the local cache + a persistent FIFO outbox first,
///   then replay through the provider when online — offline work survives
///   restarts in order, duplicate replays deduplicate by operation id,
///   conflicts keep both versions.
///
/// Sync states are truthful: `synced` only after the server committed;
/// every typed provider error maps to a visible state (offline,
/// unauthenticated, grace-readonly, sync-error banner) — none escapes as
/// an unhandled exception, and the outbox FIFO can never wedge on a
/// poison op.
final class DrivePanelController extends ChangeNotifier {
  DrivePanelController({
    required RemoteDriveProvider provider,
    LocalDriveStore? store,
    int? cacheBudgetBytes,
  }) : _provider = provider,
       _store = store ?? MemoryLocalDriveStore() {
    _cache = DriveContentCache(
      store: _store,
      budgetBytes: cacheBudgetBytes ?? FaDriveConfig.defaultCacheBudgetBytes,
    );
    _ready = _bootstrap();
  }

  /// One [LocalDriveStore] shared by the metadata/content/outbox/cursor
  /// planes; defaults to the in-memory reference implementation.
  final RemoteDriveProvider _provider;
  final LocalDriveStore _store;
  late final DriveContentCache _cache;

  /// Completes when the persistent planes (tree, outbox, cursor) are
  /// loaded; every sync awaits it so a restart starts consistent.
  Future<void> get ready => _ready;
  late Future<void> _ready;

  final List<DrivePanelEntry> _entries = [];
  final List<DriveOutboxRecord> _outbox = [];
  String? _cursor;
  DriveQuota? _quota;
  bool _loading = false;
  bool _offline = false;
  bool _unauthenticated = false;
  bool _graceReadonly = false;
  bool _quotaExceeded = false;
  String? _syncError;
  bool _flushing = false;
  bool _disposed = false;

  /// Full re-list page size (harness-fixed pagination; the engine pages
  /// until `hasMore` is false — nothing truncates the tree at a cap).
  static const _pageSize = 200;

  RemoteDriveProvider get provider => _provider;
  LocalDriveStore get store => _store;

  /// Server-reported quota; null until the first successful fetch.
  DriveQuota? get quota => _quota;

  /// True after a quotaExceeded surfaced (quota bar + 402-style state).
  /// Cleared by any healthy `quota()` read or a committed upload — the
  /// banner is a state, not a life sentence (AC5).
  bool get quotaExceeded => _quotaExceeded;

  /// True after the backend was unreachable (offline-state UI + retry).
  bool get offline => _offline;

  /// True after the session token expired (re-login prompt; local data
  /// untouched).
  bool get unauthenticated => _unauthenticated;

  /// True while the provider is in billing grace: reads work, writes are
  /// rejected server-side. Surfaced as a visible plan-state banner — the
  /// exception never escapes (AC9 truthful UI).
  bool get graceReadonly => _graceReadonly;

  /// The last non-transient sync problem surfaced as a banner (malformed
  /// payload, vanished root…) — null when the last sync was clean.
  String? get syncError => _syncError;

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

  DriveOutboxRecord? peekOutbox() => _outbox.isEmpty ? null : _outbox.first;

  // ── persistent-plane bootstrap (instant/offline browsing) ──

  Future<void> _bootstrap() async {
    if (_disposed) return;
    _outbox.addAll(await _store.readOutbox());
    _cursor = await _store.readCursor(_provider.providerId);
    final tree = await _store.readTree(_provider.providerId);
    final rows = <String, DrivePanelEntry>{
      for (final header in tree)
        header.path: DrivePanelEntry(
          path: header.path,
          name: header.name,
          isFolder: header.isFolder,
          state: DriveEntrySyncState.synced,
          id: header.id,
          size: header.size,
          baseRevision: header.revision,
        ),
    };
    for (final record in _outbox) {
      if (record.kind != DriveOutboxKind.upload) continue;
      rows[record.path] = DrivePanelEntry(
        path: record.path,
        name: record.path.substring(record.path.lastIndexOf('/') + 1),
        isFolder: false,
        state: DriveEntrySyncState.unsynced,
        size: record.bytes?.length ?? 0,
        localBytes: record.bytes,
        baseRevision: record.baseRevision,
      );
    }
    _entries
      ..clear()
      ..addAll(rows.values.toList()..sort(_byPath));
    _notify();
  }

  static int _byPath(DrivePanelEntry a, DrivePanelEntry b) =>
      a.path.compareTo(b.path);

  // ── reads (delta-sync, paginated full re-list) ──

  Future<void> refresh() async {
    if (_disposed) return;
    await _ready;
    _loading = true;
    _notify();
    try {
      if (_provider.capabilities.supportsChanges && _cursor != null) {
        try {
          await _deltaSync(_cursor!);
        } on DriveStaleCursorError {
          // The provider no longer accepts the cursor: drop it and answer
          // with a full re-list (never silent change loss).
          _cursor = null;
          await _store.clearCursor(_provider.providerId);
          await _fullSync();
        }
      } else {
        await _fullSync();
        if (_provider.capabilities.supportsChanges) {
          await _adoptInitialCursor();
        }
      }
      _offline = false;
      _unauthenticated = false;
      await _refreshQuota();
    } on DriveTransientError {
      _offline = true;
    } on DriveUnauthenticatedError {
      _unauthenticated = true;
    } on DriveGraceReadonlyError {
      _graceReadonly = true;
    } on DriveProviderError catch (error) {
      // Invalid payloads, vanished roots… surface as a banner — never an
      // unhandled async escape from an unawaited refresh (AC9).
      _syncError = error.message;
    } finally {
      _loading = false;
      _notify();
    }
  }

  /// Delta-sync from [cursor]: applies change batches in order until the
  /// provider reports no more. Stale cursors surface as
  /// [DriveStaleCursorError] (the caller full re-lists).
  Future<void> _deltaSync(String cursor) async {
    var batch = await _provider.changes(cursor);
    for (;;) {
      await _applyChangeBatch(batch);
      _cursor = batch.nextCursor;
      if (_cursor != null) {
        await _store.writeCursor(_provider.providerId, _cursor!);
      }
      if (!batch.hasMore || batch.nextCursor == null) break;
      batch = await _provider.changes(batch.nextCursor!);
    }
  }

  /// First delta handshake: `changes('')` adopts the provider's fresh
  /// cursor after a full re-list.
  Future<void> _adoptInitialCursor() async {
    if (_disposed) return;
    final batch = await _provider.changes('');
    await _applyChangeBatch(batch);
    _cursor = batch.nextCursor;
    if (_cursor != null) {
      await _store.writeCursor(_provider.providerId, _cursor!);
    }
  }

  Future<void> _applyChangeBatch(DriveChangeBatch batch) async {
    for (final change in batch.entries) {
      final header = change.header;
      switch (change.op) {
        case DriveChangeOp.upsert:
          await _store.putTreeEntry(_provider.providerId, header);
          final index = _entries.indexWhere(
            (entry) => entry.path == header.path,
          );
          if (index >= 0 &&
              (_entries[index].state == DriveEntrySyncState.unsynced ||
                  _entries[index].state == DriveEntrySyncState.conflict ||
                  _entries[index].state == DriveEntrySyncState.syncing)) {
            continue; // local-first rows outrank the server snapshot
          }
          _upsertLocal(
            DrivePanelEntry(
              path: header.path,
              name: header.name,
              isFolder: header.isFolder,
              state: DriveEntrySyncState.synced,
              id: header.id,
              size: header.size,
              baseRevision: header.revision,
            ),
          );
        case DriveChangeOp.delete:
          await _store.removeTreeEntry(_provider.providerId, header.path);
          final index = _entries.indexWhere(
            (entry) => entry.path == header.path,
          );
          if (index >= 0 &&
              _entries[index].state == DriveEntrySyncState.synced) {
            _entries.removeAt(index);
          }
      }
    }
    _notify();
  }

  /// Full re-list with harness-fixed pagination — pages until `hasMore`
  /// is false, so no page cap can truncate the tree (v4 §Denial/bloat).
  Future<void> _fullSync() async {
    final items = <DriveItemMeta>[];
    var offset = 0;
    for (;;) {
      final page = await _provider.list(
        '/',
        recursive: true,
        limit: _pageSize,
        offset: offset,
      );
      items.addAll(page.items);
      if (!page.hasMore || page.items.isEmpty) break;
      offset += page.items.length;
    }
    _mergeServerItems(items);
    await _store.replaceTree(_provider.providerId, items);
  }

  void _mergeServerItems(List<DriveItemMeta> items) {
    final remoteByPath = {for (final item in items) item.path: item};
    final merged = <DrivePanelEntry>[];
    for (final entry in _entries) {
      final remote = remoteByPath.remove(entry.path);
      if (entry.state == DriveEntrySyncState.unsynced ||
          entry.state == DriveEntrySyncState.conflict ||
          entry.state == DriveEntrySyncState.syncing ||
          entry.state == DriveEntrySyncState.error) {
        // local-first rows outrank the server listing until resolved; an
        // error row keeps its truth until the next successful op rewrites it
        merged.add(entry);
        continue;
      }
      if (remote == null) {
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
    for (final remote in remoteByPath.values) {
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
    merged.sort(_byPath);
    _entries
      ..clear()
      ..addAll(merged);
  }

  Future<void> _refreshQuota() async {
    try {
      _quota = await _provider.quota();
      // A healthy quota read clears the sticky flag (AC5 truthful states).
      _quotaExceeded = false;
    } on DriveQuotaExceededError catch (error) {
      _quota = DriveQuota(used: error.used, limit: error.limit);
      _quotaExceeded = true;
    } on DriveProviderError {
      // quota display is best-effort; the panel state stays authoritative
    }
    _notify();
  }

  // ── local-first writes ──

  /// Stages [bytes] at [path] locally and queues the upload (offline-safe,
  /// persisted through the store outbox — restarts keep the queue).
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
    final record = DriveOutboxRecord(
      operationId: _nextOperationId(path),
      kind: DriveOutboxKind.upload,
      path: path,
      bytes: bytes,
      baseRevision: existingBase,
    );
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
    _outbox.add(record);
    _store.appendOutbox(record);
    _notify();
    unawaited(flush());
  }

  /// Queues a local-first delete of an existing entry.
  void stageDelete(DrivePanelEntry entry) {
    if (entry.id == null) return;
    final record = DriveOutboxRecord(
      operationId: _nextOperationId('del-${entry.path}'),
      kind: DriveOutboxKind.delete,
      path: entry.path,
      fileId: entry.id,
      baseRevision: entry.baseRevision,
    );
    _outbox.add(record);
    _store.appendOutbox(record);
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
    _entries.sort(_byPath);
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
  /// ANY throw (typed or not) pops the op: the FIFO can never wedge on a
  /// poison op (⚠️ outbox FIFO head-of-line blocking).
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
          _popOp(op);
        } on DriveTransientError {
          _offline = true;
          _markOp(op, DriveEntrySyncState.unsynced);
          break;
        } on DriveConflictError catch (error) {
          _popOp(op);
          _markConflict(op, error.currentRevision);
        } on DriveQuotaExceededError catch (error) {
          _popOp(op);
          _quotaExceeded = true;
          _quota = DriveQuota(used: error.used, limit: error.limit);
          _markOp(op, DriveEntrySyncState.error, errorKind: 'quotaExceeded');
        } on DriveUnauthenticatedError {
          _unauthenticated = true;
          _markOp(op, DriveEntrySyncState.unsynced);
          break;
        } on DriveProviderError catch (error) {
          _popOp(op);
          _markOp(op, DriveEntrySyncState.error, errorKind: error.message);
        } on Object catch (error) {
          // Last-resort guard: an untyped throw (a buggy provider, a raw
          // decode crash) must never leave the head op wedged in `syncing`
          // blocking every queued op behind it.
          _popOp(op);
          _markOp(op, DriveEntrySyncState.error, errorKind: '$error');
        }
        _notify();
      }
    } finally {
      _flushing = false;
      _notify();
    }
  }

  void _popOp(DriveOutboxRecord op) {
    _outbox.removeWhere((queued) => queued.operationId == op.operationId);
    _store.removeOutboxRecord(op.operationId);
  }

  Future<void> _applyOp(DriveOutboxRecord op) async {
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
        await _store.putTreeEntry(_provider.providerId, committed);
        // A committed write proves the quota state moved (AC5): clear the
        // sticky banner the moment the replay succeeds.
        _quotaExceeded = false;
      case DriveOutboxKind.delete:
        final fileId = op.fileId ?? _idForPath(op.path);
        if (fileId == null) {
          // The row vanished underneath the queued delete: nothing left
          // to delete here — drop the op (typed skip, never StateError).
          return;
        }
        await _provider.delete(fileId, baseRevision: op.baseRevision);
        _entries.removeWhere((entry) => entry.path == op.path);
        await _store.removeTreeEntry(_provider.providerId, op.path);
    }
  }

  String? _idForPath(String path) => _entries
      .where((entry) => entry.path == path)
      .map((entry) => entry.id)
      .firstOrNull;

  void _markOp(
    DriveOutboxRecord op,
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
  /// A conflicted DELETE carries no local bytes — the local intent was the
  /// deletion; keep-local means dropping it (the remote file stays).
  void _markConflict(DriveOutboxRecord op, String currentRevision) {
    final index = _entries.indexWhere((entry) => entry.path == op.path);
    if (index < 0) {
      // The row vanished (concurrent resolution): materialize the
      // conflict row from the op so BOTH versions stay visible (AC4).
      _upsertLocal(
        DrivePanelEntry(
          path: op.path,
          name: op.path.substring(op.path.lastIndexOf('/') + 1),
          isFolder: false,
          state: DriveEntrySyncState.conflict,
          id: op.fileId,
          size: op.bytes?.length ?? 0,
          baseRevision: op.baseRevision,
          localBytes: op.bytes,
          conflictRemoteRevision: currentRevision,
        ),
      );
      return;
    }
    final entry = _entries[index];
    _entries[index] = DrivePanelEntry(
      path: entry.path,
      name: entry.name,
      isFolder: entry.isFolder,
      state: DriveEntrySyncState.conflict,
      id: entry.id,
      size: entry.localBytes?.length ?? entry.size,
      baseRevision: entry.baseRevision,
      localBytes: entry.localBytes,
      conflictRemoteRevision: currentRevision,
    );
  }

  // ── downloads (content plane) ──

  /// Returns the committed bytes for [entry]: the local content cache
  /// first (a hit serves offline), then the provider; downloaded bytes
  /// re-cache under the budget. Typed failures surface as the controller's
  /// truthful states and return null — never a crash, never a fake file.
  Future<Uint8List?> downloadFile(DrivePanelEntry entry) async {
    final id = entry.id;
    if (id == null) return entry.localBytes;
    final revision = entry.baseRevision;
    if (revision != null) {
      final cached = await _cache.get(_provider.providerId, id, revision);
      if (cached != null) return cached;
    }
    try {
      final builder = BytesBuilder();
      await for (final chunk in _provider.download(id)) {
        builder.add(chunk);
      }
      final bytes = builder.takeBytes();
      _offline = false;
      _unauthenticated = false;
      if (revision != null) {
        await _cache.put(_provider.providerId, id, revision, bytes);
      }
      return bytes;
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

  /// Keep local: an upload conflict re-queues the staged bytes with the
  /// server's CURRENT revision as base (ours wins, remote history keeps
  /// its copy via versions). A DELETE conflict has no local bytes —
  /// keep-local means dropping the deletion: the remote file stays and
  /// the row resolves synced (💡 the button must never be a silent no-op).
  void resolveConflictKeepLocal(DrivePanelEntry entry) {
    if (entry.state != DriveEntrySyncState.conflict) return;
    final bytes = entry.localBytes;
    if (bytes == null) {
      final revision = entry.conflictRemoteRevision;
      if (revision == null) return;
      _upsertLocal(
        DrivePanelEntry(
          path: entry.path,
          name: entry.name,
          isFolder: entry.isFolder,
          state: DriveEntrySyncState.synced,
          id: entry.id,
          size: entry.size,
          baseRevision: revision,
        ),
      );
      _notify();
      return;
    }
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
    final record = DriveOutboxRecord(
      operationId: _nextOperationId('resolve-${entry.path}'),
      kind: DriveOutboxKind.upload,
      path: entry.path,
      bytes: bytes,
      baseRevision: entry.conflictRemoteRevision,
    );
    _outbox.add(record);
    _store.appendOutbox(record);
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
