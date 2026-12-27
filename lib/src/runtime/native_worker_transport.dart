/// Native background transport: one [Isolate.spawn] worker shared by Drive
/// sync on Android, iOS, macOS, Windows and Linux.
///
/// Messages are protocol maps. The worker owns the [DriveSyncEngine], the
/// file-backed CAS store and the container-mapped disk env. The Drive
/// provider stays on the main isolate and is reached by host RPC.
///
/// Not web-safe: import through `package:flutter_agent_harness/io.dart`.
library;

import 'dart:async';
import 'dart:isolate';

import '../cloud/drive_contract.dart';
import '../cloud/drive_sync_engine.dart';
import '../env/io_execution_env.dart';
import 'drive_container_env.dart';
import 'drive_engine_client.dart';
import 'drive_worker_runtime.dart';
import 'file_drive_sync_store.dart';
import 'inline_transport.dart';
import 'runtime_protocol.dart';
import 'runtime_transport.dart';

/// Startup config sent to the native Drive worker.
final class NativeDriveWorkerConfig {
  const NativeDriveWorkerConfig({
    required this.containerRoot,
    required this.storeDirectory,
    this.mode = DriveSyncMode.eager,
    this.autoResolve = false,
  });

  final String containerRoot;
  final String storeDirectory;
  final DriveSyncMode mode;
  final bool autoResolve;

  Map<String, Object?> toMap() => {
    'containerRoot': containerRoot,
    'storeDirectory': storeDirectory,
    'mode': mode.name,
    'autoResolve': autoResolve,
  };
}

/// Host side of the native isolate transport.
final class NativeWorkerTransport implements RuntimeTransport {
  NativeWorkerTransport._(this._isolate, this._commands, this._inbox);

  final Isolate _isolate;
  final SendPort _commands;
  final ReceivePort _inbox;

  final _pending = <int, Completer<RuntimeResponse>>{};
  final _events = StreamController<RuntimeEvent>.broadcast();
  final _done = Completer<void>();
  RuntimeHostCallHandler? _hostHandler;
  bool _closed = false;

  /// Spawns the Drive worker. Throws if the isolate fails to start.
  static Future<NativeWorkerTransport> spawn(
    NativeDriveWorkerConfig config,
  ) async {
    final inbox = ReceivePort();
    final errors = ReceivePort();
    final isolate = await Isolate.spawn(
      nativeDriveWorkerMain,
      [inbox.sendPort, config.toMap()],
      onError: errors.sendPort,
      errorsAreFatal: true,
      debugName: 'fah-drive-worker',
    );
    final ready = Completer<SendPort>();
    NativeWorkerTransport? transport;
    final early = <Object?>[];
    inbox.listen((message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      final current = transport;
      if (current == null) {
        early.add(message);
        return;
      }
      current._onMessage(message);
    });
    errors.listen((error) {
      if (!ready.isCompleted) {
        ready.completeError(StateError('drive worker isolate failed: $error'));
      }
      transport?._failPending('drive worker isolate failed');
    });
    final commands = await ready.future.timeout(const Duration(seconds: 10));
    final created = NativeWorkerTransport._(isolate, commands, inbox);
    transport = created;
    for (final message in early) {
      created._onMessage(message);
    }
    early.clear();
    return created;
  }

  @override
  set hostHandler(RuntimeHostCallHandler? handler) => _hostHandler = handler;

  @override
  Stream<RuntimeEvent> get events => _events.stream;

  @override
  Future<void> get done => _done.future;

  void _onMessage(Object? message) {
    if (message is! Map) return;
    final decoded = RuntimeMessage.fromMap(message.cast<String, Object?>());
    switch (decoded) {
      case RuntimeResponse():
        _pending.remove(decoded.id)?.complete(decoded);
      case RuntimeEvent():
        if (!_events.isClosed) _events.add(decoded);
      case RuntimeHostCall():
        unawaited(_serveHost(decoded));
      case RuntimeRequest():
      case RuntimeHostResult():
        break;
    }
  }

  Future<void> _serveHost(RuntimeHostCall call) async {
    final handler = _hostHandler;
    RuntimeHostResult result;
    if (handler == null) {
      result = RuntimeHostResult.failure(
        id: call.id,
        error: const RuntimeError(
          code: 'unsupported',
          message: 'no host handler for runtime host calls',
        ),
      );
    } else {
      try {
        result = await handler(call);
      } on Object catch (error) {
        result = RuntimeHostResult.failure(
          id: call.id,
          error: RuntimeError(code: 'runtime', message: '$error'),
        );
      }
    }
    if (!_closed) _commands.send(result.toMap());
  }

  void _failPending(String message) {
    final pending = List.of(_pending.values);
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.complete(
          RuntimeResponse.failure(
            id: 0,
            error: RuntimeError(code: 'workerCrashed', message: message),
          ),
        );
      }
    }
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<RuntimeResponse> send(RuntimeRequest request) {
    if (_closed) {
      return Future.value(
        RuntimeResponse.failure(
          id: request.id,
          error: const RuntimeError(
            code: 'workerCrashed',
            message: 'native runtime transport is closed',
          ),
        ),
      );
    }
    final completer = Completer<RuntimeResponse>();
    _pending[request.id] = completer;
    _commands.send(request.toMap());
    return completer.future;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _commands.send({'v': runtimeProtocolVersion, 'kind': 'close', 'id': 0});
    _isolate.kill(priority: Isolate.beforeNextEvent);
    _inbox.close();
    _failPending('native runtime transport closed');
    await _events.close();
  }

  /// Lets the worker connect to the host provider after [hostHandler] is set.
  void startWorker() {
    if (_closed) return;
    _commands.send({'v': runtimeProtocolVersion, 'kind': 'start', 'id': 0});
  }
}

/// Isolate entrypoint. [message] is `[SendPort host, Map config]`.
Future<void> nativeDriveWorkerMain(List<Object?> message) async {
  final host = message[0]! as SendPort;
  final config = (message[1]! as Map).cast<String, Object?>();
  final inbox = ReceivePort();
  final started = Completer<void>();
  final incoming = StreamController<Object?>();
  final pendingHost = <int, Completer<RuntimeHostResult>>{};
  inbox.listen((raw) {
    if (raw is Map && raw['kind'] == 'start') {
      if (!started.isCompleted) started.complete();
      return;
    }
    if (raw is Map && raw['kind'] == 'hostResult') {
      final decoded = RuntimeMessage.fromMap(raw.cast<String, Object?>());
      if (decoded is RuntimeHostResult) {
        pendingHost.remove(decoded.id)?.complete(decoded);
      }
      return;
    }
    incoming.add(raw);
  });
  host.send(inbox.sendPort);
  await started.future;

  var hostCallId = 0;

  Future<RuntimeHostResult> callHost(RuntimeHostCall call) {
    final id = ++hostCallId;
    final completer = Completer<RuntimeHostResult>();
    pendingHost[id] = completer;
    host.send(
      RuntimeHostCall(
        id: id,
        service: call.service,
        method: call.method,
        args: call.args,
      ).toMap(),
    );
    return completer.future;
  }

  final provider = await RpcDriveSyncProvider.connect(callHost);
  final engine = DriveSyncEngine(
    provider: provider,
    store: FileDriveSyncStore(config['storeDirectory']! as String),
    env: DriveContainerEnv(
      LocalExecutionEnv(cwd: config['containerRoot']! as String),
      containerRoot: config['containerRoot']! as String,
    ),
    mode: DriveSyncMode.values.firstWhere(
      (mode) => mode.name == config['mode'],
      orElse: () => DriveSyncMode.eager,
    ),
    autoResolve: config['autoResolve'] == true,
  );
  final runtime = DriveWorkerRuntime(
    engine: engine,
    emit: (event) => host.send(event.toMap()),
  );

  await for (final raw in incoming.stream) {
    if (raw is! Map) continue;
    final map = raw.cast<String, Object?>();
    if (map['kind'] == 'close') break;
    final decoded = RuntimeMessage.fromMap(map);
    switch (decoded) {
      case RuntimeRequest():
        // Do not await: hydrate must start while flush/pull is still in
        // flight. The engine keeps its own store mutex and sync lane.
        unawaited(() async {
          final response = await runtime.handle(decoded);
          host.send(response.toMap());
        }());
      default:
        break;
    }
  }
  inbox.close();
  await incoming.close();
}

/// Starts a native worker client, or returns null when the isolate cannot
/// start so the caller can fall back to the inline transport.
Future<DriveEngineClient?> startNativeDriveClient({
  required NativeDriveWorkerConfig config,
  required DriveProviderHostHandler providerHost,
  required DriveSyncProvider provider,
}) async {
  try {
    final transport = await NativeWorkerTransport.spawn(config);
    transport.hostHandler = DriveRuntimeHostRouter(
      provider: providerHost,
    ).handle;
    transport.startWorker();
    return DriveEngineClient(
      transport: transport,
      provider: provider,
      autoResolve: config.autoResolve,
    );
  } on Object {
    return null;
  }
}
