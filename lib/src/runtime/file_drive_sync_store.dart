/// Durable file-backed CAS [DriveSyncStore] for Android, iOS, Windows,
/// macOS and Linux.
///
/// Each scope is one JSON file (`storageRevision` + payload). Saves take an
/// exclusive lock file, re-check the revision, write a temp file and rename
/// it over the snapshot so a crash never leaves a partial record.
///
/// Not web-safe: import through `package:flutter_agent_harness/io.dart`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../cloud/drive_sync_store.dart';

/// File-backed compare-and-swap Drive snapshot store.
final class FileDriveSyncStore implements DriveSyncStore {
  FileDriveSyncStore(this.directory);

  /// Directory that holds snapshot and lock files. Created on demand.
  final String directory;

  String _id(String scopeKey) =>
      sha256.convert(utf8.encode(scopeKey)).toString();

  File _snapshotFile(String scopeKey) =>
      File('$directory/${_id(scopeKey)}.json');

  File _lockFile(String scopeKey) => File('$directory/${_id(scopeKey)}.lock');

  Future<void> _ensureDir() => Directory(directory).create(recursive: true);

  /// POSIX file locks are per process, so isolates in this process also
  /// serialize on this in-memory chain. The lock file covers other processes.
  static final _processTails = <String, Future<void>>{};

  Future<T> _locked<T>(String scopeKey, Future<T> Function() action) async {
    await _ensureDir();
    final key = _lockFile(scopeKey).absolute.path;
    final previous = _processTails[key] ?? Future<void>.value();
    final gate = Completer<void>();
    _processTails[key] = gate.future;
    await previous;
    try {
      return await _fileLocked(scopeKey, action);
    } finally {
      gate.complete();
      if (identical(_processTails[key], gate.future)) {
        _processTails.remove(key);
      }
    }
  }

  Future<T> _fileLocked<T>(String scopeKey, Future<T> Function() action) async {
    final lock = await _lockFile(scopeKey).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
      return await action();
    } finally {
      try {
        await lock.unlock();
      } on Object {
        // Closing releases the lock if unlock is unsupported.
      }
      await lock.close();
    }
  }

  Future<DriveWorkspaceSnapshot> _read(String scopeKey) async {
    final file = _snapshotFile(scopeKey);
    if (!await file.exists()) return DriveWorkspaceSnapshot.empty(scopeKey);
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) {
      throw const FormatException('drive snapshot file must be a JSON object');
    }
    final record = decoded.cast<String, Object?>();
    final revision = (record['storageRevision']! as num).toInt();
    final payload = (record['payload']! as Map).cast<String, Object?>();
    return DriveWorkspaceSnapshot.fromPayload(
      payload,
      storageRevision: revision,
    );
  }

  @override
  Future<DriveWorkspaceSnapshot> load(String scopeKey) =>
      _locked(scopeKey, () => _read(scopeKey));

  @override
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) => _locked(snapshot.scopeKey, () async {
    final current = await _read(snapshot.scopeKey);
    if (current.storageRevision != expectedStorageRevision ||
        snapshot.storageRevision != expectedStorageRevision) {
      throw DriveStoreConcurrencyException(snapshot.scopeKey);
    }
    final revision = expectedStorageRevision + 1;
    final payload = (jsonDecode(jsonEncode(snapshot.payloadJson())) as Map)
        .cast<String, Object?>();
    final body = jsonEncode({'storageRevision': revision, 'payload': payload});
    final target = _snapshotFile(snapshot.scopeKey);
    final temp = File(
      '${target.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    await temp.writeAsString(body, flush: true);
    await temp.rename(target.path);
    return DriveWorkspaceSnapshot.fromPayload(
      payload,
      storageRevision: revision,
    );
  });
}
