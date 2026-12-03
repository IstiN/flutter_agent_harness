import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:typed_data';

import '../env/execution_env.dart';
import 'drive_provider.dart';
import 'local_drive_store.dart';

typedef OutboxIdPair = (String, String);

/// The persistent [LocalDriveStore]: every plane (tree, content, outbox,
/// cursors) lives in plain files under one [ExecutionEnv] directory, so a
/// restart (a fresh instance over the same env) reads back exactly what
/// the previous instance wrote — the store itself keeps zero state.
///
/// On the Flutter app's platform env this IS the documented substrate
/// ("IndexedDB snapshot on web, plain files on IO" — the same persistence
/// home the other app stores use), so the local-first panel planes
/// survive reloads and offline staging survives restarts. Corrupt or
/// half-written files read back as empty (the panel must boot), and
/// opaque server strings (provider/file ids, revisions, operation ids)
/// are base64url-encoded into filesystem-safe key segments.
final class EnvLocalDriveStore implements LocalDriveStore {
  EnvLocalDriveStore({required ExecutionEnv env, this.root = 'drive'})
    : _env = env; // ignore: prefer_initializing_formals

  final ExecutionEnv _env;

  /// Directory under the env root holding every drive plane.
  final String root;

  // ── key/path helpers ──

  /// base64url (no padding): every byte of an opaque server string maps
  /// into the A-Z a-z 0-9 - _ alphabet — filesystem-safe, collision-free.
  static String _key(String raw) =>
      base64Url.encode(utf8.encode(raw)).replaceAll('=', '');

  String _treePath(String providerId) => '$root/tree/${_key(providerId)}.json';

  String _contentPath(String providerId, String fileId, String revision) =>
      '$root/content/${_key(providerId)}/'
      '${_key(fileId)}@${_key(revision)}.bin';

  String _blobPath(String operationId) =>
      '$root/outbox/blobs/${_key(operationId)}.bin';

  String get _indexPath => '$root/outbox/records.jsonl';

  String _cursorPath(String providerId) =>
      '$root/cursor/${_key(providerId)}.txt';

  Future<void> _ensureParentDir(String path) async {
    final slash = path.lastIndexOf('/');
    if (slash <= 0) return;
    await _env.createDir(path.substring(0, slash));
  }

  Future<void> _writeBytes(String path, Uint8List bytes) async {
    await _ensureParentDir(path);
    final result = await _env.writeBinaryFile(path, bytes);
    if (result.isErr) _log('write failed at $path — ${result.errorOrNull}');
  }

  Future<void> _writeText(String path, String text) =>
      _writeBytes(path, utf8.encode(text));

  Future<Uint8List?> _readBytes(String path) =>
      _env.readBinaryFile(path).then((result) => result.valueOrNull);

  Future<String?> _readText(String path) async {
    final bytes = await _readBytes(path);
    return bytes == null ? null : utf8.decode(bytes);
  }

  void _log(String message) {
    developer.log(message, name: 'fa.drive', level: 900);
  }

  // ── metadata plane (the tree) ──

  @override
  Future<void> replaceTree(String providerId, List<DriveItemMeta> headers) =>
      _writeText(
        _treePath(providerId),
        jsonEncode([for (final header in headers) header.toJson()]),
      );

  @override
  Future<void> putTreeEntry(String providerId, DriveItemMeta header) async {
    final tree = (await readTree(
      providerId,
    )).where((existing) => existing.path != header.path).toList();
    tree.add(header);
    await replaceTree(providerId, tree);
  }

  @override
  Future<void> removeTreeEntry(String providerId, String path) async {
    final tree = (await readTree(
      providerId,
    )).where((existing) => existing.path != path).toList();
    await replaceTree(providerId, tree);
  }

  @override
  Future<List<DriveItemMeta>> readTree(String providerId) async {
    final text = await _readText(_treePath(providerId));
    if (text == null) return const [];
    // Shape-tolerant decode (gh-2573 review): valid JSON with the wrong
    // shape — an object instead of a list, entries that are not records,
    // records with missing/mis-typed fields — throws TypeError, not
    // FormatException. The doc promise is "the panel must boot", so
    // malformed entries are dropped (mirroring the outbox index's
    // null-tolerant decode) and a wrong-shape file reads back as empty.
    try {
      return _decodeTree(jsonDecode(text));
    } on FormatException {
      _log('corrupt tree at ${_treePath(providerId)} — reads back as empty');
      return const [];
    } on TypeError {
      _log(
        'wrong-shape tree at ${_treePath(providerId)} — reads back as '
        'empty',
      );
      return const [];
    }
  }

  /// Decodes an already-parsed tree payload, dropping malformed entries
  /// (each entry is decoded defensively — see [_metaFromEntry]).
  List<DriveItemMeta> _decodeTree(Object decoded) {
    if (decoded is! List) return const [];
    final metas = <DriveItemMeta>[];
    for (final entry in decoded) {
      final meta = _metaFromEntry(entry);
      if (meta != null) metas.add(meta);
    }
    return List.unmodifiable(metas);
  }

  /// One tree entry, shape-tolerantly: non-map entries and records with
  /// missing/mis-typed fields decode to null (dropped) instead of
  /// escaping a TypeError toward the controller's bootstrap.
  DriveItemMeta? _metaFromEntry(Object? entry) {
    if (entry is! Map) return null;
    try {
      return DriveItemMeta.fromJson(entry.cast<String, Object?>());
    } on Object catch (error) {
      if (error is! FormatException && error is! TypeError) rethrow;
      return null;
    }
  }

  @override
  Future<void> clearTree(String providerId) =>
      _removeLogged(_treePath(providerId));

  // ── content plane (lazy, on demand) ──

  @override
  Future<void> putContent(
    String providerId,
    String fileId,
    String revision,
    Uint8List bytes,
  ) => _writeBytes(_contentPath(providerId, fileId, revision), bytes);

  @override
  Future<Uint8List?> readContent(
    String providerId,
    String fileId,
    String revision,
  ) => _readBytes(_contentPath(providerId, fileId, revision));

  @override
  Future<void> removeContent(
    String providerId,
    String fileId,
    String revision,
  ) => _removeLogged(_contentPath(providerId, fileId, revision));

  @override
  Future<void> clearContent(String providerId) =>
      _removeLogged('$root/content/${_key(providerId)}', recursive: true);

  Future<void> _removeLogged(String path, {bool recursive = false}) async {
    final result = await _env.remove(path, recursive: recursive, force: true);
    if (result.isErr) _log('remove failed at $path — ${result.errorOrNull}');
  }

  // ── writes plane (persistent ordered outbox) ──

  /// Encodes one record for the JSONL index: every field EXCEPT the bytes
  /// (uploads carry their staged bytes in a side blob file keyed by the
  /// operation id; the index line lands only after its blob is durable).
  static Map<String, Object?> _recordJson(DriveOutboxRecord record) => {
    'operationId': record.operationId,
    'kind': record.kind.name,
    'path': record.path,
    'baseRevision': ?record.baseRevision,
    'fileId': ?record.fileId,
  };

  static DriveOutboxRecord? _recordFromJson(Object? line) {
    if (line is! Map) return null;
    return _recordFromMap(line.cast<String, Object?>());
  }

  static DriveOutboxRecord? _recordFromMap(Map<String, Object?> map) {
    final ids = _outboxIds(map);
    return ids == null
        ? null
        : DriveOutboxRecord(
            operationId: ids.$1,
            kind: map['kind'] == 'delete'
                ? DriveOutboxKind.delete
                : DriveOutboxKind.upload,
            path: ids.$2,
            baseRevision: map['baseRevision'] as String?,
            fileId: map['fileId'] as String?,
          );
  }

  static OutboxIdPair? _outboxIds(Map<String, Object?> map) {
    final operationId = map['operationId'];
    final path = map['path'];
    return operationId is String && path is String ? (operationId, path) : null;
  }

  DriveOutboxRecord _withBytes(DriveOutboxRecord record, Uint8List bytes) =>
      DriveOutboxRecord(
        operationId: record.operationId,
        kind: record.kind,
        path: record.path,
        bytes: bytes,
        baseRevision: record.baseRevision,
        fileId: record.fileId,
      );

  @override
  Future<void> appendOutbox(DriveOutboxRecord record) async {
    final bytes = record.bytes;
    if (bytes != null) await _writeBytes(_blobPath(record.operationId), bytes);
    await _ensureParentDir(_indexPath);
    final result = await _env.appendFile(
      _indexPath,
      '${jsonEncode(_recordJson(record))}\n',
    );
    if (result.isErr) _log('outbox append failed — ${result.errorOrNull}');
  }

  /// Decodes one index line. An upload whose blob file is gone (torn
  /// append, browser eviction) reads back as absent — a record without
  /// its staged bytes can never replay truthfully.
  Future<DriveOutboxRecord?> _decodeLine(String line) async {
    final record = _decodeRecordJson(line);
    if (record == null) return null;
    if (record.kind != DriveOutboxKind.upload) return record;
    return _attachBlob(record);
  }

  Future<DriveOutboxRecord?> _attachBlob(DriveOutboxRecord record) async {
    final blob = await _readBytes(_blobPath(record.operationId));
    return blob == null ? null : _withBytes(record, blob);
  }

  DriveOutboxRecord? _decodeRecordJson(String line) {
    try {
      return _recordFromJson(jsonDecode(line));
    } on FormatException {
      _log('outbox index: corrupt line skipped');
      return null;
    } on TypeError {
      // A wrong-typed field (e.g. "baseRevision": 42) throws TypeError,
      // not FormatException — skip the line like any other corrupt one.
      _log('outbox index: wrong-shape line skipped');
      return null;
    }
  }

  @override
  Future<List<DriveOutboxRecord>> readOutbox() async {
    final text = await _readText(_indexPath);
    return text == null ? const [] : _decodeIndex(text);
  }

  Future<List<DriveOutboxRecord>> _decodeIndex(String text) async {
    final records = <DriveOutboxRecord>[];
    for (final line in text.split('\n')) {
      await _decodeInto(line, records);
    }
    return records;
  }

  Future<void> _decodeInto(String line, List<DriveOutboxRecord> records) async {
    if (line.trim().isEmpty) return;
    final record = await _decodeLine(line);
    if (record != null) records.add(record);
  }

  @override
  Future<void> removeOutboxRecord(String operationId) async {
    final records = await readOutbox();
    await _rewriteIndex(records, dropOperationId: operationId);
    await _removeLogged(_blobPath(operationId));
  }

  @override
  Future<void> replaceOutbox(List<DriveOutboxRecord> records) async {
    for (final record in records) {
      final bytes = record.bytes;
      if (bytes != null) {
        await _writeBytes(_blobPath(record.operationId), bytes);
      }
    }
    await _rewriteIndex(records);
  }

  Future<void> _rewriteIndex(
    List<DriveOutboxRecord> records, {
    String? dropOperationId,
  }) => _writeText(
    _indexPath,
    [
      for (final record in records)
        if (record.operationId != dropOperationId)
          jsonEncode(_recordJson(record)),
    ].join('\n'),
  );

  // ── delta-sync cursors ──

  @override
  Future<String?> readCursor(String providerId) =>
      _readText(_cursorPath(providerId));

  @override
  Future<void> writeCursor(String providerId, String cursor) =>
      _writeText(_cursorPath(providerId), cursor);

  @override
  Future<void> clearCursor(String providerId) =>
      _removeLogged(_cursorPath(providerId));
}
