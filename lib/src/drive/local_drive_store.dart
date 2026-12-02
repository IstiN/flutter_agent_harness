import 'dart:typed_data';

import 'drive_provider.dart';

/// The local persistence abstraction all three local-first planes talk to
/// (gh-2573 v4): the metadata tree cache, the content cache, the ordered
/// outbox and the per-provider delta-sync cursors. Engine code NEVER talks
/// to browser/platform APIs directly — a platform-backed store (IndexedDB
/// on web, app-support files on native, session dir on CLI) is a swap-in
/// implementation of this same interface ([MemoryLocalDriveStore] is the
/// in-memory reference). Eviction/budget policy lives in the engine
/// ([DriveContentCache]), not in a store implementation.
abstract interface class LocalDriveStore {
  // ── metadata plane (the tree) ──

  /// Replaces the whole cached tree for [providerId] (a full re-list
  /// result). Headers only — never bytes.
  Future<void> replaceTree(String providerId, List<DriveItemMeta> headers);

  /// Inserts or updates one header.
  Future<void> putTreeEntry(String providerId, DriveItemMeta header);

  /// Removes one header by path (delta-sync delete).
  Future<void> removeTreeEntry(String providerId, String path);

  /// The cached headers (any order; the engine sorts). Instant/offline
  /// browsing is served from here, never from the network.
  Future<List<DriveItemMeta>> readTree(String providerId);

  // ── content plane (lazy, on demand) ──

  /// Caches [bytes] for a committed file version.
  Future<void> putContent(
    String providerId,
    String fileId,
    String revision,
    Uint8List bytes,
  );

  /// The cached bytes for exactly this revision, or null (cache miss →
  /// the engine fetches through the provider, verifies and re-caches).
  Future<Uint8List?> readContent(
    String providerId,
    String fileId,
    String revision,
  );

  /// Evicts one cached content entry (LRU victim).
  Future<void> removeContent(
    String providerId,
    String fileId,
    String revision,
  );

  /// Evicts the whole content plane for [providerId] (provider switch,
  /// credential reset).
  Future<void> clearContent(String providerId);

  /// Drop the cached tree too (stale-cursor recovery keeps only a
  /// re-list's result, not two trees).
  Future<void> clearTree(String providerId);

  // ── writes plane (persistent ordered outbox) ──

  /// Appends one operation to the FIFO outbox (ordered replay).
  Future<void> appendOutbox(DriveOutboxRecord record);

  /// The queued operations in FIFO order. Survives restarts by contract.
  Future<List<DriveOutboxRecord>> readOutbox();

  /// Removes one operation (committed, resolved, or last-resort dropped).
  Future<void> removeOutboxRecord(String operationId);

  /// Replaces the whole outbox (boot restore order).
  Future<void> replaceOutbox(List<DriveOutboxRecord> records);

  // ── delta-sync cursors ──

  Future<String?> readCursor(String providerId);

  Future<void> writeCursor(String providerId, String cursor);

  Future<void> clearCursor(String providerId);
}

/// One queued write-plane operation, persisted through [LocalDriveStore].
/// [operationId] is stable across replays — providers deduplicate it, so a
/// flaky transport or a restart never duplicates bytes.
final class DriveOutboxRecord {
  const DriveOutboxRecord({
    required this.operationId,
    required this.kind,
    required this.path,
    this.bytes,
    this.baseRevision,
  });

  final String operationId;
  final DriveOutboxKind kind;

  /// Absolute POSIX drive path.
  final String path;

  /// The staged bytes (uploads only); null for deletes.
  final Uint8List? bytes;

  /// Conditional-write base revision (the conflict guard).
  final String? baseRevision;

  DriveOutboxRecord withBytes(Uint8List bytes) => DriveOutboxRecord(
    operationId: operationId,
    kind: kind,
    path: path,
    bytes: bytes,
    baseRevision: baseRevision,
  );
}

/// The outbox operation kind.
enum DriveOutboxKind { upload, delete }

/// The in-memory [LocalDriveStore] reference implementation (every
/// platform). Persistence-backed implementations swap in per platform —
/// this class stays the correctness baseline for the engine's contracts.
final class MemoryLocalDriveStore implements LocalDriveStore {
  final Map<String, Map<String, DriveItemMeta>> _trees = {};
  final Map<String, Map<String, Uint8List>> _content = {};
  final List<DriveOutboxRecord> _outboxQueue = [];
  final Map<String, String> _cursors = {};

  @override
  Future<void> replaceTree(String providerId, List<DriveItemMeta> headers) async {
    _trees[providerId] = {
      for (final header in headers) header.path: header,
    };
  }

  @override
  Future<void> putTreeEntry(String providerId, DriveItemMeta header) async {
    _trees.putIfAbsent(providerId, () => {})[header.path] = header;
  }

  @override
  Future<void> removeTreeEntry(String providerId, String path) async {
    _trees[providerId]?.remove(path);
  }

  @override
  Future<List<DriveItemMeta>> readTree(String providerId) async =>
      _trees[providerId]?.values.toList() ?? const [];

  @override
  Future<void> putContent(
    String providerId,
    String fileId,
    String revision,
    Uint8List bytes,
  ) async {
    final plane = _content.putIfAbsent(providerId, () => {});
    plane['$fileId@$revision'] = bytes;
  }

  @override
  Future<Uint8List?> readContent(
    String providerId,
    String fileId,
    String revision,
  ) async =>
      _content[providerId]?['$fileId@$revision'];

  @override
  Future<void> removeContent(
    String providerId,
    String fileId,
    String revision,
  ) async {
    _content[providerId]?.remove('$fileId@$revision');
  }

  @override
  Future<void> clearContent(String providerId) async {
    _content.remove(providerId);
  }

  @override
  Future<void> clearTree(String providerId) async {
    _trees.remove(providerId);
  }

  @override
  Future<void> appendOutbox(DriveOutboxRecord record) async {
    _outboxQueue.add(record);
  }

  @override
  Future<List<DriveOutboxRecord>> readOutbox() async =>
      List.unmodifiable(_outboxQueue);

  @override
  Future<void> removeOutboxRecord(String operationId) async {
    _outboxQueue.removeWhere((record) => record.operationId == operationId);
  }

  @override
  Future<void> replaceOutbox(List<DriveOutboxRecord> records) async {
    _outboxQueue
      ..clear()
      ..addAll(records);
  }

  @override
  Future<String?> readCursor(String providerId) async => _cursors[providerId];

  @override
  Future<void> writeCursor(String providerId, String cursor) async {
    _cursors[providerId] = cursor;
  }

  @override
  Future<void> clearCursor(String providerId) async {
    _cursors.remove(providerId);
  }
}

/// The content-plane budget policy (engine-owned, per the v4 ticket): an
/// LRU window over a [LocalDriveStore]'s content plane under
/// [budgetBytes]. Put-through: the engine verifies a downloaded payload
/// (sha256 when the header carries one) BEFORE caching, so the cache never
/// holds bytes the provider did not commit.
final class DriveContentCache {
  DriveContentCache({
    required this.store,
    this.budgetBytes = 200 * 1024 * 1024,
  });

  final LocalDriveStore store;
  final int budgetBytes;

  final Map<String, int> _sizes = {};
  final List<String> _lru = [];

  String _key(String providerId, String fileId, String revision) =>
      '$providerId\x1f$fileId\x1f$revision';

  /// Caches verified [bytes]; evicts least-recently-used entries while
  /// over budget.
  Future<void> put(
    String providerId,
    String fileId,
    String revision,
    Uint8List bytes,
  ) async {
    final key = _key(providerId, fileId, revision);
    await store.putContent(providerId, fileId, revision, bytes);
    _touch(key, bytes.length);
    await _evictOverBudget(providerId);
  }

  Future<Uint8List?> get(
    String providerId,
    String fileId,
    String revision,
  ) async {
    final key = _key(providerId, fileId, revision);
    final bytes = await store.readContent(providerId, fileId, revision);
    if (bytes != null) _touch(key, bytes.length);
    return bytes;
  }

  Future<void> clear(String providerId) async {
    await store.clearContent(providerId);
    _sizes.removeWhere((key, _) => key.startsWith('$providerId\x1f'));
    _lru.removeWhere((key) => key.startsWith('$providerId\x1f'));
  }

  void _touch(String key, int size) {
    _lru
      ..remove(key)
      ..add(key);
    _sizes[key] = size;
  }

  Future<void> _evictOverBudget(String providerId) async {
    while (_lru.isNotEmpty && _totalBytes > budgetBytes) {
      final victim = _lru.removeAt(0);
      _sizes.remove(victim);
      final parts = victim.split('\x1f');
      if (parts.length == 3) {
        await store.removeContent(parts[0], parts[1], parts[2]);
      }
    }
  }

  int get _totalBytes => _sizes.values.fold(0, (sum, size) => sum + size);
}
