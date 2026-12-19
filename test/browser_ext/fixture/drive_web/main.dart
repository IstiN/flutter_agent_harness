// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2635 — the drive web E2E fixture entry, compiled by
// drive_web_e2e_test.dart with `dart compile js` and served to headless
// Chrome next to the PRODUCTION IndexedDB helpers (fs_store.js +
// drive_store.js). The page exposes one JSON-string op API,
// `window.__driveE2e(opJson) → Promise<resultJson>`, that the Dart test
// drives over CDP; every reload of the page rebuilds this whole stack from
// the real IndexedDB databases — the reload path the VM suites cannot
// reach.
//
// The wired stack mirrors `DriveSyncWiring._buildStack` at boot: the
// sandbox FS is a `MemoryExecutionEnv` mirrored into IndexedDB by
// `PersistentWebExecutionEnv` (`IdbFsSnapshotStore` — production web
// persistence), the sync snapshot store is the real `IdbDriveSyncStore`
// (the `drive_store.js` CAS envelope), and the engine is the SDK
// `DriveSyncEngine` in lazy mode with `HydratingEnv` mounting the whole
// sandbox. Only the REMOTE is scripted: `ScriptedRemoteDriveProvider` —
// the LazyFakeProvider shape, backed by localStorage (per-origin, shared
// by tabs, survives reloads — the honest stand-in for the extension's
// remote drive). Engine semantics stay with the IT suite (IT-DEV-*); this
// entry exists so the web persistence layer runs against a real browser.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:fa/sandbox/fs_persistence_web.dart' show createFsSnapshotStore;
import 'package:fa/sandbox/persistent_web_env.dart';
import 'package:fa/sandbox/unload_flush.dart' show bindUnloadFlush;
import 'package:fa/services/cloud/idb_drive_sync_store.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:web/web.dart' as web;

@JS('__fahFsUseStorageNamespace')
external void _useFsStorageNamespace(String namespace);

Future<void> main() async {
  // Per-tab boot epoch: the test positively confirms a reload as a NEW
  // process by waiting for this counter to advance (a pre-navigation
  // evaluate can still see the previous page's globals).
  final epoch =
      (int.tryParse(web.window.sessionStorage.getItem('driveE2eEpoch') ?? '') ??
          0) +
      1;
  web.window.sessionStorage.setItem('driveE2eEpoch', '$epoch');
  web.window.setProperty('__driveE2e'.toJS, _handleOp.toJS);
}

Future<JSString> _handleOp(JSString opJson) async {
  var result = <String, Object?>{};
  try {
    result = await _dispatch(jsonDecode(opJson.toDart) as Map<String, Object?>);
  } on Object catch (error, stack) {
    result = {'ok': false, 'error': 'op_failed', 'message': '$error\n$stack'};
  }
  return jsonEncode(result).toJS;
}

// ── the wired stack (one per page process) ──

MemoryExecutionEnv? _inner;
PersistentWebExecutionEnv? _persistent;
IdbDriveSyncStore? _store;
ScriptedRemoteDriveProvider? _provider;
DriveSyncEngine? _engine;
HydratingEnv? _hydrating;
DriveMountScope? _scope;
CloudIdentity? _identity;
Future<Map<String, Object?>>? _pendingRead;

const _providerId = 'e2e-drive';
const _connectionId = 'connection-1';

Future<Map<String, Object?>> _dispatch(Map<String, Object?> op) async {
  switch (op['op']) {
    case 'init':
      // A namespace is one device: `fs_store.js` names BOTH the sandbox FS
      // database and the drive database after it (`<ns>:drive`), so two
      // namespaces never share a record.
      _useFsStorageNamespace(op['namespace']! as String);
      _inner = MemoryExecutionEnv(cwd: '/');
      _persistent = await PersistentWebExecutionEnv.restore(
        _inner!,
        createFsSnapshotStore(),
      );
      // Production parity: the pagehide/visibilitychange flush (a real
      // CDP reload fires beforeunload) rides the same binding boot uses.
      bindUnloadFlush(_persistent!);
      _store = IdbDriveSyncStore();
      _provider = ScriptedRemoteDriveProvider();
      _engine = DriveSyncEngine(
        provider: _provider!,
        store: _store!,
        env: _persistent!,
        mode: DriveSyncMode.lazy,
      );
      _hydrating = HydratingEnv(inner: _persistent!, sandboxRoot: '/');
      return {'ok': true};

    case 'signIn':
      _identity = CloudIdentity(
        tenantId: op['tenant']! as String,
        subject: op['subject']! as String,
        deviceId: op['deviceId']! as String,
        authGeneration: (op['generation'] as int?) ?? 1,
      );
      _scope = DriveMountScope.forIdentity(
        providerId: _providerId,
        connectionId: _connectionId,
        identity: _identity!,
      );
      _hydrating!.wire(engine: _engine!, scope: _scope!, identity: _identity!);
      return {'ok': true, 'mountKey': _scope!.mountKey};

    case 'signOut':
      _hydrating?.unwireIdentity();
      _identity = null;
      return {'ok': true};

    case 'seed':
      _provider!.seed(op['path']! as String, op['text']! as String);
      return {'ok': true};

    case 'write':
      (await _hydrating!.writeFile(
        op['path']! as String,
        op['text']! as String,
      )).getOrThrow();
      return {'ok': true};

    case 'flush':
      final snapshot = await _engine!.flush(_scope!, _identity!);
      // The fs mirror persists debounced; flush it so a reload right after
      // the drive flush sees the bytes (production has the unload flush).
      await _persistent!.flush();
      return {
        'ok': true,
        'pending': snapshot.pending.length,
        'uploads': _provider!.uploadCalls,
        'storageRevision': snapshot.storageRevision,
      };

    case 'pull':
      final snapshot = await _engine!.pull(_scope!, _identity!);
      return {
        'ok': true,
        'storageRevision': snapshot.storageRevision,
        'downloads': _provider!.downloadCalls,
        'files': _geometryOf(snapshot),
      };

    case 'read':
      return _readOp(op['path']! as String);

    case 'readNoWait':
      // Kicks the read without awaiting it: the hydration runs (and hangs
      // inside a gated download) while the page stays responsive for the
      // reload under it.
      _pendingRead = _readOp(op['path']! as String);
      return {'ok': true, 'started': true};

    case 'readResult':
      return await _pendingRead!;

    case 'list':
      final listing = (await _hydrating!.listDir(
        op['path']! as String,
      )).getOrThrow();
      return {
        'ok': true,
        'entries': [
          for (final info in listing)
            {
              'name': info.name,
              'size': info.size,
              'isDirectory': info.kind == FileKind.directory,
            },
        ],
      };

    case 'innerExists':
      final mapped = _hydrating!.mapPath(op['path']! as String);
      final exists = await _persistent!.exists(mapped);
      return {'ok': true, 'exists': exists.getOrThrow()};

    case 'state':
      final snapshot = _scope == null
          ? null
          : await _store!.load(_scope!.mountKey);
      return {
        'ok': true,
        'wired': _identity != null,
        'storageRevision': snapshot?.storageRevision ?? 0,
        'pending': snapshot?.pending.length ?? 0,
        'downloads': _provider?.downloadCalls ?? 0,
        'uploads': _provider?.uploadCalls ?? 0,
        'files': snapshot == null ? <String, Object?>{} : _geometryOf(snapshot),
      };

    case 'blockDownloads':
      _provider!.armDownloadGate();
      return {'ok': true};

    case 'releaseDownloads':
      _provider!.releaseDownloadGate();
      return {'ok': true};

    case 'casStaleSave':
      // The real IndexedDB transaction: a save whose expected revision no
      // longer matches must reject typed, having written nothing.
      final snapshot = await _store!.load(_scope!.mountKey);
      try {
        await _store!.save(
          snapshot,
          expectedStorageRevision: snapshot.storageRevision - 1,
        );
        return {'ok': true, 'concurrency': false};
      } on DriveStoreConcurrencyException {
        return {'ok': true, 'concurrency': true};
      }

    case 'casRetrySave':
      final snapshot = await _store!.load(_scope!.mountKey);
      final saved = await _store!.save(
        snapshot,
        expectedStorageRevision: snapshot.storageRevision,
      );
      return {
        'ok': true,
        'concurrency': false,
        'storageRevision': saved.storageRevision,
      };
  }
  throw StateError('unknown op: $op');
}

Future<Map<String, Object?>> _readOp(String path) async {
  final result = await _hydrating!.readTextFile(path);
  if (result.isOk) {
    return {'ok': true, 'text': result.getOrThrow()};
  }
  final error = result.errorOrNull!;
  return {'ok': false, 'error': error.code.name, 'message': error.message};
}

Map<String, Object?> _geometryOf(DriveWorkspaceSnapshot snapshot) => {
  for (final entry in snapshot.files.entries)
    entry.key: {
      'status': entry.value.status.name,
      'contentLocal': entry.value.contentLocal,
      'size': entry.value.size,
      'remoteRevision': entry.value.remoteRevision,
      'localRevision': entry.value.localRevision,
      'modifiedAt': entry.value.modifiedAt?.toIso8601String(),
      'mime': entry.value.mime,
      'isDirectory': entry.value.isDirectory,
    },
};

/// The remote drive stand-in: the LazyFakeProvider shape over localStorage —
/// per-origin (shared by every tab of the profile) and reload-proof, which
/// is what a real remote drive is from the page's perspective.
final class ScriptedRemoteDriveProvider implements DriveSyncProvider {
  ScriptedRemoteDriveProvider() {
    final raw = web.window.localStorage.getItem(_storageKey);
    _remote = (raw == null || raw.isEmpty)
        ? {'records': <String, Object?>{}, 'history': <Object?>[]}
        : jsonDecode(raw) as Map<String, Object?>;
  }

  static const _storageKey = '__driveE2eRemote';

  late Map<String, Object?> _remote;
  int downloadCalls = 0;
  int uploadCalls = 0;
  Completer<void>? _gate;

  Map<String, String> get _records =>
      (_remote['records']! as Map).cast<String, String>();

  Map<String, Object?>? _recordAt(String absolutePath) {
    final raw = _records[absolutePath];
    if (raw == null) return null;
    return (jsonDecode(raw) as Map).cast<String, Object?>();
  }

  List<RemoteDriveItem> get _history => [
    for (final item in _remote['history']! as List)
      _itemFromMap((item! as Map).cast<String, Object?>()),
  ];

  void _persist() =>
      web.window.localStorage.setItem(_storageKey, jsonEncode(_remote));

  /// Plants a remote file (the LazyFakeProvider seeding shape: the revision
  /// counter bumps per path).
  void seed(String path, String text) {
    final bytes = Uint8List.fromList(utf8.encode(text));
    final item = RemoteDriveItem(
      path: DrivePath.parse(path),
      revision: 'r${_bumpRevision(path)}',
      sha256: cryptoSha256(bytes),
      size: bytes.length,
      modifiedAt: DateTime.utc(2026, 1, 1),
      mime: 'text/markdown',
    );
    _records[path] = jsonEncode({
      'item': _itemToMap(item),
      'bytes': base64Encode(bytes),
    });
    _remote['history'] = [...?_remote['history'] as List?, _itemToMap(item)];
    _persist();
  }

  /// The per-path revision counter, persisted with the remote (the
  /// LazyFakeProvider `revisions` map).
  int _bumpRevision(String path) {
    final revisions = ((_remote['revisions'] ??= <String, Object?>{}) as Map)
        .cast<String, Object?>();
    final next = ((revisions[path] ?? 0) as num).toInt() + 1;
    revisions[path] = next;
    return next;
  }

  void armDownloadGate() {
    _gate = Completer<void>();
  }

  void releaseDownloadGate() {
    _gate?.complete();
    _gate = null;
  }

  @override
  String get providerId => _providerId;

  @override
  DriveCapabilities get capabilities => const DriveCapabilities(
    deltaCursors: true,
    conditionalWrites: true,
    revisions: true,
    hashes: true,
    move: false,
    trash: true,
    maxFileBytes: 1024 * 1024,
  );

  @override
  Future<DriveResult<List<RemoteDriveItem>>> list(DriveListRequest r) async =>
      DriveResult.ok(_history);

  @override
  Future<DriveResult<RemoteDriveItem>> get(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    final record = _recordAt(path.absolute);
    if (record == null) return _failure(DriveErrorKind.notFound);
    return DriveResult.ok(
      _itemFromMap((record['item']! as Map).cast<String, Object?>()),
    );
  }

  @override
  Future<DriveResult<RemoteDriveDownload>> download(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    downloadCalls++;
    final gate = _gate;
    if (gate != null) await gate.future;
    final record = _recordAt(path.absolute);
    if (record == null) return _failure(DriveErrorKind.notFound);
    return DriveResult.ok(
      RemoteDriveDownload(
        item: _itemFromMap((record['item']! as Map).cast<String, Object?>()),
        bytes: Uint8List.fromList(base64Decode(record['bytes']! as String)),
      ),
    );
  }

  @override
  Future<DriveResult<RemoteDriveItem>> upload(DriveUploadRequest r) async {
    uploadCalls++;
    final current = _recordAt(r.path.absolute);
    final currentRevision = (current?['item'] as Map?)?['revision'] as String?;
    if (currentRevision != r.baseRevision) {
      return _failure(DriveErrorKind.preconditionFailed);
    }
    final item = RemoteDriveItem(
      path: r.path,
      revision: 'r${_bumpRevision(r.path.absolute)}',
      sha256: cryptoSha256(r.bytes),
      size: r.bytes.length,
      modifiedAt: DateTime.utc(2026, 1, 2),
      mime: r.contentType,
    );
    _records[r.path.absolute] = jsonEncode({
      'item': _itemToMap(item),
      'bytes': base64Encode(r.bytes),
    });
    _remote['history'] = [...?_remote['history'] as List?, _itemToMap(item)];
    _persist();
    return DriveResult.ok(item);
  }

  @override
  Future<DriveResult<RemoteDriveItem>> delete(DriveDeleteRequest r) async {
    final item = RemoteDriveItem(
      path: r.path,
      revision: 'r${_bumpRevision(r.path.absolute)}',
      sha256: null,
      size: 0,
      modifiedAt: DateTime.utc(2026, 1, 3),
      deleted: true,
    );
    _records[r.path.absolute] = jsonEncode({
      'item': _itemToMap(item),
      'bytes': '',
    });
    _remote['history'] = [...?_remote['history'] as List?, _itemToMap(item)];
    _persist();
    return DriveResult.ok(item);
  }

  @override
  Future<DriveResult<DriveChangesPage>> changes(DriveChangesRequest r) async {
    final offset = r.cursor == null ? 0 : int.parse(r.cursor!);
    final history = _history;
    return DriveResult.ok(
      DriveChangesPage(items: history.skip(offset).toList()),
    );
  }

  DriveResult<T> _failure<T>(DriveErrorKind kind) =>
      DriveResult.failure(DriveProviderException(kind, 'scripted $kind'));

  Map<String, Object?> _itemToMap(RemoteDriveItem item) => {
    'path': item.path.absolute,
    'revision': item.revision,
    'sha256': item.sha256,
    'size': item.size,
    'modifiedAt': item.modifiedAt.toIso8601String(),
    'isDirectory': item.isDirectory,
    'deleted': item.deleted,
    'mime': item.mime,
  };

  RemoteDriveItem _itemFromMap(Map<String, Object?> map) => RemoteDriveItem(
    path: DrivePath.parse(map['path']! as String),
    revision: map['revision'] as String?,
    sha256: map['sha256'] as String?,
    size: map['size']! as int,
    modifiedAt: DateTime.parse(map['modifiedAt']! as String).toUtc(),
    isDirectory: (map['isDirectory'] as bool?) ?? false,
    deleted: (map['deleted'] as bool?) ?? false,
    mime: map['mime'] as String?,
  );
}
