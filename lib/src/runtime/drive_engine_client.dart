/// Host-side client with the same call shape as [DriveSyncEngine].
///
/// [HydratingEnv] and the app's Drive controller can hold either a local
/// engine or this client through [DriveEngineApi]. Calls become protocol
/// requests on a [RuntimeTransport]; snapshot-change events become the
/// listener callbacks the UI already uses.
library;

import 'dart:async';
import 'dart:typed_data';

import '../cloud/drive_contract.dart';
import '../cloud/drive_sync_engine.dart';
import '../cloud/drive_sync_store.dart';
import '../product/fa_product_config.dart' show CloudIdentity;
import 'drive_worker_runtime.dart';
import 'runtime_protocol.dart';
import 'runtime_transport.dart';

/// Call shape shared by [DriveSyncEngine] and [DriveEngineClient].
abstract interface class DriveEngineApi {
  DriveSyncProvider get provider;
  DriveSyncStore get store;
  bool get autoResolve;

  void addSnapshotListener(void Function(String scopeKey) listener);
  void removeSnapshotListener(void Function(String scopeKey) listener);
  void notifySnapshotChanged(String scopeKey);
  void noteLocalMutation(DrivePath path);

  Future<DriveWorkspaceSnapshot> enqueueUpload(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
    Uint8List bytes, {
    bool writeLocal = true,
  });

  Future<DriveWorkspaceSnapshot> enqueueDelete(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path, {
    bool removeLocal = true,
  });

  Future<DriveWorkspaceSnapshot> markTooLarge(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
    int size,
  );

  Future<DriveWorkspaceSnapshot> refencePending(
    DriveMountScope scope,
    CloudIdentity identity,
  );

  Future<DriveWorkspaceSnapshot> flush(
    DriveMountScope scope,
    CloudIdentity identity, {
    bool respectRetryAt = false,
  });

  Future<DriveWorkspaceSnapshot> pull(
    DriveMountScope scope,
    CloudIdentity identity, {
    bool forceReconcile = false,
  });

  Future<DriveWorkspaceSnapshot> hydrate(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  );

  Future<DriveWorkspaceSnapshot> evictToBudget(
    DriveMountScope scope,
    CloudIdentity identity,
    int budgetBytes,
  );

  Future<DriveWorkspaceSnapshot> resolveConflictKeepLocal(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  );

  Future<DriveWorkspaceSnapshot> resolveConflictAcceptRemote(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  );
}

/// Read-only view of the runtime-owned store. Loads cross the transport;
/// saves stay inside the runtime.
final class DriveEngineClientStore implements DriveSyncStore {
  DriveEngineClientStore(this._client);

  final DriveEngineClient _client;

  @override
  Future<DriveWorkspaceSnapshot> load(String scopeKey) async {
    final response = await _client._request('drive.snapshot', {
      'scopeKey': scopeKey,
    });
    return decodeDriveSnapshot(
      (response['snapshot']! as Map).cast<String, Object?>(),
    );
  }

  @override
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) {
    throw UnsupportedError(
      'the Drive store is owned by the background runtime',
    );
  }
}

/// [DriveEngineApi] that forwards to a [DriveWorkerRuntime] over [transport].
final class DriveEngineClient implements DriveEngineApi {
  DriveEngineClient({
    required this.transport,
    required this.provider,
    this.autoResolve = false,
  }) {
    store = DriveEngineClientStore(this);
    _events = transport.events.listen(_onEvent);
  }

  final RuntimeTransport transport;

  /// Host-side provider. Capabilities are read locally; the runtime reaches
  /// the same provider through host RPC.
  @override
  final DriveSyncProvider provider;

  @override
  late DriveSyncStore store;

  @override
  final bool autoResolve;

  final _listeners = <void Function(String scopeKey)>{};
  late final StreamSubscription<RuntimeEvent> _events;
  int _nextId = 0;

  void _onEvent(RuntimeEvent event) {
    if (event.topic != 'drive.snapshotChanged') return;
    final scopeKey = event.data['scopeKey'];
    if (scopeKey is! String) return;
    notifySnapshotChanged(scopeKey);
  }

  @override
  void addSnapshotListener(void Function(String scopeKey) listener) =>
      _listeners.add(listener);

  @override
  void removeSnapshotListener(void Function(String scopeKey) listener) =>
      _listeners.remove(listener);

  @override
  void notifySnapshotChanged(String scopeKey) {
    for (final listener in List.of(_listeners)) {
      listener(scopeKey);
    }
  }

  @override
  void noteLocalMutation(DrivePath path) {
    unawaited(
      _request('drive.noteLocalMutation', {
        'path': path.absolute,
      }).catchError((_) => const <String, Object?>{}),
    );
  }

  Future<Map<String, Object?>> _request(
    String method,
    Map<String, Object?> params,
  ) async {
    final response = await transport.send(
      RuntimeRequest(id: ++_nextId, method: method, params: params),
    );
    if (response.isOk) return response.result;
    throw _decodeFailure(response.error!);
  }

  Future<DriveWorkspaceSnapshot> _snapshot(
    String method,
    Map<String, Object?> params,
  ) async {
    final result = await _request(method, params);
    return decodeDriveSnapshot(
      (result['snapshot']! as Map).cast<String, Object?>(),
    );
  }

  Map<String, Object?> _args(
    DriveMountScope scope,
    CloudIdentity identity, [
    DrivePath? path,
  ]) => {
    'scope': encodeScope(scope),
    'identity': encodeIdentity(identity),
    if (path != null) 'path': path.absolute,
  };

  @override
  Future<DriveWorkspaceSnapshot> enqueueUpload(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
    Uint8List bytes, {
    bool writeLocal = true,
  }) => _snapshot('drive.enqueueUpload', {
    ..._args(scope, identity, path),
    'bytes': encodeBytes(bytes),
    'writeLocal': writeLocal,
  });

  @override
  Future<DriveWorkspaceSnapshot> enqueueDelete(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path, {
    bool removeLocal = true,
  }) => _snapshot('drive.enqueueDelete', {
    ..._args(scope, identity, path),
    'removeLocal': removeLocal,
  });

  @override
  Future<DriveWorkspaceSnapshot> markTooLarge(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
    int size,
  ) => _snapshot('drive.markTooLarge', {
    ..._args(scope, identity, path),
    'size': size,
  });

  @override
  Future<DriveWorkspaceSnapshot> refencePending(
    DriveMountScope scope,
    CloudIdentity identity,
  ) => _snapshot('drive.refencePending', _args(scope, identity));

  @override
  Future<DriveWorkspaceSnapshot> flush(
    DriveMountScope scope,
    CloudIdentity identity, {
    bool respectRetryAt = false,
  }) => _snapshot('drive.flush', {
    ..._args(scope, identity),
    'respectRetryAt': respectRetryAt,
  });

  @override
  Future<DriveWorkspaceSnapshot> pull(
    DriveMountScope scope,
    CloudIdentity identity, {
    bool forceReconcile = false,
  }) => _snapshot('drive.pull', {
    ..._args(scope, identity),
    'forceReconcile': forceReconcile,
  });

  @override
  Future<DriveWorkspaceSnapshot> hydrate(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  ) => _snapshot('drive.hydrate', _args(scope, identity, path));

  @override
  Future<DriveWorkspaceSnapshot> evictToBudget(
    DriveMountScope scope,
    CloudIdentity identity,
    int budgetBytes,
  ) => _snapshot('drive.evictToBudget', {
    ..._args(scope, identity),
    'budgetBytes': budgetBytes,
  });

  @override
  Future<DriveWorkspaceSnapshot> resolveConflictKeepLocal(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  ) =>
      _snapshot('drive.resolveConflictKeepLocal', _args(scope, identity, path));

  @override
  Future<DriveWorkspaceSnapshot> resolveConflictAcceptRemote(
    DriveMountScope scope,
    CloudIdentity identity,
    DrivePath path,
  ) => _snapshot(
    'drive.resolveConflictAcceptRemote',
    _args(scope, identity, path),
  );

  Future<void> close() async {
    await _events.cancel();
    await transport.close();
  }
}

Object _decodeFailure(RuntimeError error) {
  if (error.code == 'storeConcurrency') {
    return DriveStoreConcurrencyException(error.message);
  }
  final details = error.details;
  if (details != null && details['kind'] is String) {
    return DriveProviderException(
      DriveErrorKind.values.firstWhere(
        (kind) => kind.name == details['kind'],
        orElse: () => DriveErrorKind.transient,
      ),
      details['message'] as String? ?? error.message,
      statusCode: (details['statusCode'] as num?)?.toInt(),
      retryAfter: details['retryAfterMs'] is num
          ? Duration(milliseconds: (details['retryAfterMs']! as num).toInt())
          : null,
      providerOperationId: details['providerOperationId'] as String?,
    );
  }
  if (error.code == 'invalidArgument') {
    return StateError(error.message);
  }
  return StateError('drive runtime ${error.code}: ${error.message}');
}
