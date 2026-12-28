/// Native background transport for the agent runtime: one `Isolate.spawn`
/// worker on Android, iOS, macOS, Windows and Linux that hosts
/// [AgentWorkerRuntime] (agents, sessions, pure-Dart tools, and optional
/// direct disk sandbox via [LocalExecutionEnv]) and prepares ready-to-render
/// [AgentViewModel] snapshots off the UI isolate.
///
/// Not web-safe: import through `package:flutter_agent_harness/io.dart`.
library;

import 'dart:async';
import 'dart:isolate';

import '../env/execution_env.dart';
import '../env/io_execution_env.dart';
import 'agent_runtime_client.dart';
import 'agent_worker_runtime.dart';
import 'inline_transport.dart';
import 'runtime_protocol.dart';
import 'runtime_transport.dart';

/// Host side of the native agent isolate transport.
final class NativeAgentWorkerTransport implements RuntimeTransport {
  NativeAgentWorkerTransport._(
    this._isolate,
    this._commands,
    this._inbox,
    this._errors,
  );

  final Isolate _isolate;
  final SendPort _commands;
  final ReceivePort _inbox;
  final ReceivePort _errors;

  final _pending = <int, Completer<RuntimeResponse>>{};
  final _events = StreamController<RuntimeEvent>.broadcast();
  final _done = Completer<void>();
  RuntimeHostCallHandler? _hostHandler;
  bool _closed = false;

  /// Spawns the agent worker. Throws if the isolate fails to start.
  static Future<NativeAgentWorkerTransport> spawn(
    Map<String, Object?> config,
  ) async {
    final inbox = ReceivePort();
    final errors = ReceivePort();
    Isolate? isolate;
    try {
      isolate = await Isolate.spawn(
        nativeAgentWorkerMain,
        [inbox.sendPort, config],
        onError: errors.sendPort,
        errorsAreFatal: true,
        debugName: 'fah-agent-worker',
      );
      final ready = Completer<SendPort>();
      NativeAgentWorkerTransport? transport;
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
          ready.completeError(
            StateError('agent worker isolate failed: $error'),
          );
        }
        transport?._onWorkerError(error);
      });
      final commands = await ready.future.timeout(const Duration(seconds: 10));
      final created = NativeAgentWorkerTransport._(
        isolate,
        commands,
        inbox,
        errors,
      );
      transport = created;
      for (final message in early) {
        created._onMessage(message);
      }
      early.clear();
      return created;
    } on Object {
      isolate?.kill(priority: Isolate.immediate);
      inbox.close();
      errors.close();
      rethrow;
    }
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
            error: RuntimeError(code: 'closed', message: message),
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
            code: 'closed',
            message: 'native agent runtime transport is closed',
          ),
        ),
      );
    }
    final completer = Completer<RuntimeResponse>();
    _pending[request.id] = completer;
    _commands.send(request.toMap());
    return completer.future;
  }

  void _onWorkerError(Object? error) {
    if (_closed) return;
    _closed = true;
    _inbox.close();
    _errors.close();
    _failPending('agent worker isolate failed: $error');
    if (!_events.isClosed) {
      unawaited(_events.close());
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _commands.send({'v': runtimeProtocolVersion, 'kind': 'close', 'id': 0});
    _isolate.kill(priority: Isolate.beforeNextEvent);
    _inbox.close();
    _errors.close();
    _failPending('native agent runtime transport closed');
    if (!_events.isClosed) {
      await _events.close();
    }
  }
}

/// Shell adapter that routes `exec()` to the host over RPC (for mobile
/// WASM / plugin shells that cannot run directly inside a background isolate),
/// while all file I/O remains direct on disk via [LocalExecutionEnv].
final class _RpcHostShell implements Shell {
  _RpcHostShell(this._callHost);

  final AgentHostCallSender _callHost;

  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) async {
    final response = await _callHost(
      RuntimeHostCall(
        id: 0,
        service: RuntimeHostService.fileEnv,
        method: 'exec',
        args: {
          'command': command,
          if (options?.cwd != null) 'workingDirectory': options!.cwd,
          if (options?.timeout != null)
            'timeoutMs': options!.timeout!.inMilliseconds,
        },
      ),
    );
    if (!response.isOk) {
      return Err(
        ExecutionError(
          ExecutionErrorCode.unknown,
          response.error?.message ?? 'host shell failed',
        ),
      );
    }
    final stdout = '${response.result['stdout'] ?? ''}';
    final stderr = '${response.result['stderr'] ?? ''}';
    if (stdout.isNotEmpty) options?.onStdout?.call(stdout);
    if (stderr.isNotEmpty) options?.onStderr?.call(stderr);
    return Ok(
      ShellExecResult(
        exitCode: (response.result['exitCode'] as num?)?.toInt() ?? 0,
        stdout: stdout,
        stderr: stderr,
      ),
    );
  }
}

/// Isolate entrypoint. [message] is `[SendPort host, Map config]`.
Future<void> nativeAgentWorkerMain(List<Object?> message) async {
  final host = message[0]! as SendPort;
  final config = (message[1]! as Map).cast<String, Object?>();
  final inbox = ReceivePort();
  final incoming = StreamController<Object?>();
  final pendingHost = <int, Completer<RuntimeHostResult>>{};
  inbox.listen((raw) {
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

  ExecutionEnv? sandbox;
  final sandboxRoot = config['sandboxRoot'];
  if (sandboxRoot is String && sandboxRoot.isNotEmpty) {
    final shellViaHost = config['shellViaHost'] == true;
    sandbox = LocalExecutionEnv(
      cwd: sandboxRoot,
      shell: shellViaHost ? _RpcHostShell(callHost) : null,
    );
  }

  final runtime = AgentWorkerRuntime(
    emit: (event) => host.send(event.toMap()),
    callHost: callHost,
    config: config,
    env: sandbox,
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
      // Do not await: cancel, approve and snapshots must be handled while a
      // prompt is still running.
      unawaited(() async {
        final response = await runtime.handle(request);
        host.send(response.toMap());
      }());
    }
  }
  runtime.close();
  inbox.close();
  await incoming.close();
}

/// Starts a native agent runtime client, or returns null when the isolate
/// cannot start so the caller can fall back to the inline transport.
Future<AgentRuntimeClient?> startNativeAgentClient({
  Map<String, Object?> config = const {},
  RuntimeHostCallHandler? hostHandler,
}) async {
  try {
    final transport = await NativeAgentWorkerTransport.spawn(config);
    if (hostHandler != null) transport.hostHandler = hostHandler;
    return AgentRuntimeClient(transport: transport);
  } on Object {
    return null;
  }
}

/// Starts an inline agent runtime client (fallback / tests).
AgentRuntimeClient startInlineAgentClient({
  Map<String, Object?> config = const {},
  RuntimeHostCallHandler? hostHandler,
}) {
  final client = AgentRuntimeClient.inline(
    (transport) => AgentWorkerRuntime(
      emit: transport.emit,
      callHost: transport.callHost,
      config: config,
    ),
  );
  if (hostHandler != null) client.transport.hostHandler = hostHandler;
  return client;
}
