/// Dart Web Worker entrypoint for the shared background runtime.
///
/// Phase 2c: Drive sync. Phase 3b: the same worker can also own the live
/// sandbox (`MemoryExecutionEnv` + `MemoryShell` + IndexedDB persistence)
/// and the [AgentWorkerRuntime], which prepares ready-to-render view
/// models. Unified ownership is selected by the `unified` start flag; the
/// default keeps the Phase 2 Drive behavior (files via host RPC).
///
/// Compiled by `scripts/build_product_web.dart` with `dart compile js -O2`
/// into `fah_drive_worker.js`, next to `drive_store.js`. The build prepends
/// `importScripts` for the product namespace and the IndexedDB helpers.
///
/// The worker owns [DriveSyncEngine] and the IndexedDB CAS store. Sandbox
/// files and the Drive provider (JS extension + token) stay on the main
/// thread and are reached through host RPC.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:fa/sandbox/fs_persistence_web.dart';
import 'package:fa/sandbox/memory_shell.dart';
import 'package:fa/sandbox/persistent_web_env.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

@JS('self')
external JSObject get _self;

@JS('globalThis')
external JSObject get _globalThis;

JSAny? _toJs(Object? value) {
  if (value == null) return null;
  if (value is String) return value.toJS;
  if (value is bool) return value.toJS;
  if (value is num) return value.toJS;
  if (value is Map) {
    final object = JSObject();
    value.forEach((key, item) {
      object.setProperty('$key'.toJS, _toJs(item));
    });
    return object;
  }
  if (value is Iterable) {
    return [for (final item in value) _toJs(item)].toJS;
  }
  return value.jsify();
}

Object? _normalize(Object? value) {
  if (value is Map) {
    return <String, Object?>{
      for (final entry in value.entries) '${entry.key}': _normalize(entry.value),
    };
  }
  if (value is List) {
    return <Object?>[for (final item in value) _normalize(item)];
  }
  return value;
}

void _post(Map<String, Object?> message) {
  _self.callMethod('postMessage'.toJS, _toJs(message));
}

@JS('__fahDriveLoad')
external JSPromise<JSAny?> _loadJs(String scopeKey);

@JS('__fahDriveSave')
external JSPromise<JSAny?> _saveJs(
  String scopeKey,
  int expectedRevision,
  String payloadJson,
);

/// IndexedDB CAS store owned by the worker. JSON encoding stays in the
/// worker, so the main thread does not serialize snapshots.
final class WorkerIdbDriveSyncStore implements DriveSyncStore {
  /// Last decoded snapshot per scope. IndexedDB still returns the stored
  /// revision so a write from another tab is noticed, but an unchanged
  /// revision skips JSON parsing, base64 decoding and SHA-256 of every
  /// pending operation payload.
  final Map<String, DriveWorkspaceSnapshot> _decoded = {};
  int _loads = 0;
  int _cacheHits = 0;
  int _saves = 0;

  @override
  Future<DriveWorkspaceSnapshot> load(String scopeKey) async {
    final sw = Stopwatch()..start();
    final raw = _normalize((await _loadJs(scopeKey).toDart).dartify());
    _loads++;
    if (raw == null) {
      _decoded.remove(scopeKey);
      return DriveWorkspaceSnapshot.empty(scopeKey);
    }
    if (raw is! Map) {
      throw const FormatException('invalid IndexedDB drive record');
    }
    final revision = raw['storageRevision'];
    if (revision is! num || revision < 1) {
      throw const FormatException('invalid drive storage revision');
    }
    final rev = revision.toInt();
    final cached = _decoded[scopeKey];
    if (cached != null && cached.storageRevision == rev) {
      _cacheHits++;
      _logPerf('load-hit', cached, sw.elapsedMilliseconds);
      return cached;
    }
    final payload = jsonDecode(raw['payloadJson']! as String);
    final decoded = DriveWorkspaceSnapshot.fromPayload(
      (payload as Map).cast<String, Object?>(),
      storageRevision: rev,
    );
    _decoded[scopeKey] = decoded;
    _logPerf('load-decode', decoded, sw.elapsedMilliseconds);
    return decoded;
  }

  @override
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) async {
    final sw = Stopwatch()..start();
    final payloadJson = jsonEncode(snapshot.payloadJson());
    try {
      final raw = _normalize(
        (await _saveJs(
          snapshot.scopeKey,
          expectedStorageRevision,
          payloadJson,
        ).toDart).dartify(),
      );
      _saves++;
      if (raw is! Map) {
        throw const FormatException('invalid IndexedDB drive record');
      }
      final revision = raw['storageRevision'];
      if (revision is! num || revision < 1) {
        throw const FormatException('invalid drive storage revision');
      }
      // The CAS stored this payload. Decoding the returned JSON would
      // base64-decode and SHA-256 every pending payload again.
      final retained = snapshot.copyWith(
        storageRevision: revision.toInt(),
        files: Map<String, DriveFileState>.of(snapshot.files),
        pending: List<DriveOperationRecord>.of(snapshot.pending),
      );
      _decoded[snapshot.scopeKey] = retained;
      _logPerf('save', retained, sw.elapsedMilliseconds);
      return retained;
    } catch (error) {
      if (_isConcurrency(error)) {
        _decoded.remove(snapshot.scopeKey);
        throw DriveStoreConcurrencyException(snapshot.scopeKey);
      }
      rethrow;
    }
  }

  void _logPerf(String kind, DriveWorkspaceSnapshot snapshot, int ms) {
    final slow = ms >= 200;
    final tick = (_loads + _saves) % 20 == 0;
    if (!slow && !tick) return;
    var pendingBytes = 0;
    for (final op in snapshot.pending) {
      pendingBytes += op.bytes.length;
    }
    // ignore: avoid_print
    print(
      '[perf] worker-drive-store $kind ms=$ms loads=$_loads '
      'hits=$_cacheHits saves=$_saves pending=${snapshot.pending.length} '
      'pendingBytes=$pendingBytes rev=${snapshot.storageRevision}',
    );
  }

  static bool _isConcurrency(Object? error) {
    if (error is Map) return error['name'] == 'DriveStoreConcurrency';
    try {
      final any = error as JSAny?;
      if (any != null && any.isA<JSObject>()) {
        final name = (any as JSObject).getProperty('name'.toJS);
        if (name.dartify() == 'DriveStoreConcurrency') return true;
      }
    } on Object {
      // Fall through to the string check.
    }
    return '$error'.contains('DriveStoreConcurrency');
  }
}

Future<void> main() async {
  final incoming = StreamController<Object?>();
  final started = Completer<Map<String, Object?>>();
  final pendingHost = <int, Completer<RuntimeHostResult>>{};

  _self.setProperty(
    'onmessage'.toJS,
    ((JSObject event) {
      final data = _normalize(event.getProperty('data'.toJS).dartify());
      if (data is Map && data['kind'] == 'start') {
        if (!started.isCompleted) {
          started.complete(data.cast<String, Object?>());
        }
        return;
      }
      if (data is Map && data['kind'] == 'hostResult') {
        final decoded = RuntimeMessage.fromMap(data.cast<String, Object?>());
        if (decoded is RuntimeHostResult) {
          pendingHost.remove(decoded.id)?.complete(decoded);
        }
        return;
      }
      incoming.add(data);
    }).toJS,
  );

  _post({'kind': 'ready'});
  final config = await started.future;

  final namespace = config['storageNamespace'];
  if (namespace is String && namespace.isNotEmpty) {
    _globalThis.setProperty('__faProductStorageNamespace'.toJS, namespace.toJS);
  }

  var hostCallId = 0;
  Future<RuntimeHostResult> callHost(RuntimeHostCall call) {
    final id = ++hostCallId;
    final completer = Completer<RuntimeHostResult>();
    pendingHost[id] = completer;
    _post(
      RuntimeHostCall(
        id: id,
        service: call.service,
        method: call.method,
        args: call.args,
      ).toMap(),
    );
    return completer.future;
  }

  final unified = config['unified'] == true;
  final useHostEnv = config['useHostEnv'] == true;
  final initDrive = config['initDrive'] != false;
  ExecutionEnv? sandbox;
  MemoryShell? sandboxShell;
  if (unified) {
    sandboxShell = MemoryShell(browserWebShell: true);
    final memory = MemoryExecutionEnv(cwd: '/', shell: sandboxShell);
    sandboxShell.attach(memory);
    try {
      sandbox = await PersistentWebExecutionEnv.restore(
        memory,
        IdbFsSnapshotStore(),
      );
    } on Object {
      sandbox = memory;
    }
  } else if (useHostEnv) {
    sandbox = RpcExecutionEnv(callHost);
  }

  DriveWorkerRuntime? driveRuntime;
  if (initDrive) {
    try {
    final provider = await RpcDriveSyncProvider.connect(callHost);
    final engine = DriveSyncEngine(
      provider: provider,
      store: WorkerIdbDriveSyncStore(),
      env: sandbox ?? RpcExecutionEnv(callHost),
      mode: DriveSyncMode.values.firstWhere(
        (mode) => mode.name == config['mode'],
        orElse: () => DriveSyncMode.lazy,
      ),
      autoResolve: config['autoResolve'] == true,
    );
    driveRuntime = DriveWorkerRuntime(
      engine: engine,
      emit: (event) => _post(event.toMap()),
    );
    } on Object {
      driveRuntime = null;
    }
  }

  final effectiveConfig = <String, Object?>{
    if (unified) 'persistSessions': true,
    ...config,
  };
  final agentRuntime = AgentWorkerRuntime(
    emit: (event) => _post(event.toMap()),
    callHost: callHost,
    config: effectiveConfig,
    env: sandbox,
    shell: sandboxShell,
    drive: driveRuntime,
  );

  await for (final raw in incoming.stream) {
    if (raw is! Map) continue;
    final map = raw.cast<String, Object?>();
    if (map['kind'] == 'close') break;
    final RuntimeMessage decoded;
    try {
      decoded = RuntimeMessage.fromMap(map);
    } on Object {
      continue;
    }
    if (decoded case final RuntimeRequest request) {
      unawaited(() async {
        final response = await agentRuntime.handle(request);
        _post(response.toMap());
      }());
    }
  }
}
