// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// A scripted [RemoteDriveProvider] for controller-level IT tests:
/// offline/flaky transport, auth expiry, quota lapse, conflicts and
/// operationId dedupe — the seam contract the drive panel depends on.
final class FakeScriptedDriveProvider implements RemoteDriveProvider {
  FakeScriptedDriveProvider({this.limit = 10000});

  @override
  final String providerId = 'fake-scripted';

  bool offline = false;
  bool authExpired = false;
  bool graceReadonly = false;

  /// When true, reads (list/changes/quota/download) ALSO throw the grace
  /// error — models backends that gate the whole API during grace.
  bool graceReadonlyBlocksReads = false;
  int limit;

  /// Delta-sync simulation: when true the fake declares supportsChanges
  /// and answers changes(cursor) from the in-memory tree.
  bool deltaSync = false;

  /// When set, the NEXT changes(cursor) throws DriveStaleCursorError once
  /// (server cursor retention trim) and the flag resets.
  bool armStaleCursor = false;

  /// When > 0, list() honors the paging contract (limit/offset/hasMore)
  /// with this page size — exercises the engine's pagination loop.
  int? pagingPageSize;

  /// When set, the NEXT upload commit throws an UNTYPED (non-DriveProvider)
  /// exception — models the poison-pill path the outbox FIFO must survive.
  bool armUntypedCommitThrow = false;
  int untypedCommitThrows = 0;

  /// When set, the NEXT list() throws DriveInvalidResponseError (malformed
  /// payload) once — models a broken backend payload on refresh.
  bool armInvalidListResponse = false;

  /// When non-empty, changes(cursor) pops batches from this queue instead
  /// of answering from the tree — scripts multi-page delta syncs and
  /// delete/op sequences the tree alone cannot express.
  final List<DriveChangeBatch> scriptedBatches = [];

  /// When set, the NEXT download(id) throws this error once — exercises
  /// the controller's typed download failure branches.
  Object? armDownloadError;

  int _changesGeneration = 0;

  @override
  DriveProviderCapabilities get capabilities => DriveProviderCapabilities(
    supportsChanges: deltaSync,
    supportsVersions: true,
    supportsRename: true,
  );

  @override
  Future<DriveChangeBatch> changes(String cursor) async {
    _guard(true);
    if (scriptedBatches.isNotEmpty) {
      return scriptedBatches.removeAt(0);
    }
    if (armStaleCursor) {
      armStaleCursor = false;
      throw const DriveStaleCursorError();
    }
    _changesGeneration += 1;
    return DriveChangeBatch(
      entries: [
        for (final file in _files.values)
          DriveChangeEntry(op: DriveChangeOp.upsert, header: file.meta()),
      ],
      nextCursor: 'gen-$_changesGeneration',
      hasMore: false,
    );
  }

  final Map<String, _FakeFile> _files = {};
  final Set<String> _committedOps = {};
  int _bytesThisSession = 0;

  /// When set, the NEXT upload fails mid-stream once (quota lapse) and the
  /// flag resets itself — models IT-3.
  bool armMidUploadQuotaLapse = false;

  /// When > 0, the first N flush attempts fail transiently (flaky
  /// transport, IT-2) before succeeding.
  int flakyFailuresRemaining = 0;

  int get committedFileCount => _files.length;

  int get committedBytes => _bytesThisSession;

  Iterable<String> get paths => _files.keys;

  bool hasOperationId(String operationId) =>
      _committedOps.contains(operationId);

  Uint8List bytesOf(String path) => _files[path]!.bytes;

  @override
  Future<DriveListResult> list(
    String folderPath, {
    bool recursive = false,
    int? limit,
    int offset = 0,
  }) async {
    _guard(true);
    if (armInvalidListResponse) {
      armInvalidListResponse = false;
      throw const DriveInvalidResponseError('items is not a list');
    }
    final items = [
      for (final file in _files.values)
        if (recursive || _isDirectChild(folderPath, file.path)) file.meta(),
    ];
    final pageSize = pagingPageSize;
    if (pageSize != null) {
      final page = items.skip(offset).take(pageSize).toList(growable: false);
      return DriveListResult(
        items: page,
        hasMore: offset + page.length < items.length,
        total: items.length,
      );
    }
    return DriveListResult(
      items: items.skip(offset).toList(),
      hasMore: false,
      total: items.length,
    );
  }

  bool _isDirectChild(String folder, String path) {
    if (!path.startsWith(folder == '/' ? '/' : '$folder/')) return false;
    final rest = path.substring(folder == '/' ? 0 : folder.length);
    return !rest.substring(1).contains('/');
  }

  @override
  Future<DriveUploadHandle> openUpload(DriveUploadIntent intent) async {
    _guard(false);
    final existing = _files[intent.path];
    if (intent.baseRevision != null) {
      if (existing == null || existing.revision != intent.baseRevision) {
        throw DriveConflictError(existing?.revision ?? '');
      }
    }
    if (_bytesThisSession + intent.size > limit) {
      throw DriveQuotaExceededError(_bytesThisSession, limit);
    }
    if (armMidUploadQuotaLapse) {
      armMidUploadQuotaLapse = false;
      throw DriveQuotaExceededError(_bytesThisSession, limit);
    }
    return _FakeUploadHandle(this, intent);
  }

  @override
  Stream<List<int>> download(String id, {String? revision}) async* {
    _guard(true);
    if (armDownloadError != null) {
      final error = armDownloadError;
      armDownloadError = null;
      throw error!;
    }
    for (final file in _files.values) {
      if (file.id == id) {
        yield file.bytes;
        return;
      }
    }
    throw const DriveNotFoundError('');
  }

  @override
  Future<DriveItemMeta> meta(String id) async {
    _guard(true);
    for (final file in _files.values) {
      if (file.id == id) return file.meta();
    }
    throw const DriveNotFoundError('');
  }

  @override
  Future<List<DriveItemVersion>> versions(String id) async {
    _guard(true);
    for (final file in _files.values) {
      if (file.id == id) return file.versionHistory;
    }
    throw const DriveNotFoundError('');
  }

  @override
  Future<DriveItemMeta> rename(
    String id,
    String newPath, {
    String? ifMatch,
  }) async {
    _guard(false);
    for (final file in _files.values) {
      if (file.id == id) {
        if (ifMatch != null && ifMatch != file.revision) {
          throw DriveConflictError(file.revision);
        }
        _files.remove(file.path);
        file.path = newPath;
        _files[newPath] = file;
        return file.meta();
      }
    }
    throw const DriveNotFoundError('');
  }

  @override
  Future<void> delete(String id, {String? baseRevision}) async {
    _guard(false);
    for (final file in _files.values) {
      if (file.id == id) {
        if (baseRevision != null && baseRevision != file.revision) {
          throw DriveConflictError(file.revision);
        }
        _files.remove(file.path);
        return;
      }
    }
    throw const DriveNotFoundError('');
  }

  @override
  Future<DriveQuota> quota() async {
    _guard(true);
    return DriveQuota(used: _bytesThisSession, limit: limit);
  }

  void _guard(bool read) {
    if (authExpired) throw const DriveUnauthenticatedError();
    if (offline) throw const DriveTransientError(null, 'offline');
    if (!read && graceReadonly) throw const DriveGraceReadonlyError();
    if (read && graceReadonly && graceReadonlyBlocksReads) {
      throw const DriveGraceReadonlyError();
    }
  }

  DriveItemMeta _commit(DriveUploadIntent intent, Uint8List bytes) {
    if (_committedOps.contains(intent.operationId)) {
      final existing = _files[intent.path];
      if (existing == null ||
          sha256.convert(existing.bytes).toString() != intent.sha256) {
        throw const DriveInvalidResponseError(
          'operation replayed with a different payload',
        );
      }
      return existing.meta();
    }
    _committedOps.add(intent.operationId);
    final existing = _files[intent.path];
    final _FakeFile next;
    if (existing == null) {
      next = _FakeFile(
        id: 'id-${intent.path.hashCode.abs()}',
        path: intent.path,
        bytes: bytes,
      );
    } else {
      next = existing..bytes = bytes;
    }
    if (existing != null) {
      final previous = existing.meta(
        modifiedAt: DateTime.fromMillisecondsSinceEpoch(0),
      );
      next.versionHistory.add(
        DriveItemVersion(
          revision: previous.revision,
          size: previous.size,
          modifiedAt: previous.modifiedAt!,
          sha256: previous.sha256,
        ),
      );
    }
    next.revision = existing == null ? 'r1' : _bump(existing.revision);
    _bytesThisSession += bytes.length;
    _files[next.path] = next;
    return next.meta();
  }

  static String _bump(String revision) =>
      'r${int.parse(revision.substring(1)) + 1}';
}

final class _FakeUploadHandle implements DriveUploadHandle {
  _FakeUploadHandle(this._provider, this._intent);

  final FakeScriptedDriveProvider _provider;
  final DriveUploadIntent _intent;

  @override
  Future<DriveItemMeta> upload(Stream<List<int>> body) async {
    final builder = BytesBuilder();
    await for (final chunk in body) {
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    if (sha256.convert(bytes).toString() != _intent.sha256) {
      throw const DriveInvalidResponseError('sha mismatch');
    }
    if (_provider.armUntypedCommitThrow) {
      _provider.armUntypedCommitThrow = false;
      _provider.untypedCommitThrows += 1;
      // Deliberately NOT a DriveProviderError: the poison-pill shape the
      // flush loop must survive without wedging the FIFO.
      throw FormatException('commit returned garbage');
    }
    return _provider._commit(_intent, bytes);
  }

  @override
  Future<void> abort() async {}
}

final class _FakeFile {
  _FakeFile({required this.id, required this.path, required this.bytes});

  final String id;
  String path;
  Uint8List bytes;
  String revision = 'r1';
  final List<DriveItemVersion> versionHistory = [];

  DriveItemMeta meta({DateTime? modifiedAt}) => DriveItemMeta(
    id: id,
    path: path,
    name: path.substring(path.lastIndexOf('/') + 1),
    isFolder: false,
    size: bytes.length,
    revision: revision,
    sha256: sha256.convert(bytes).toString(),
    modifiedAt: modifiedAt,
  );
}

/// Helper for tests building staged content.
Uint8List fakeDriveBytes(String text) => Uint8List.fromList(utf8.encode(text));
