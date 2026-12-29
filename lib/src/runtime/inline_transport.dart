/// In-process [RuntimeTransport]: the host and the shared Drive runtime run
/// in the same isolate. Used by tests and as the fallback when a worker or
/// isolate fails to start.
///
/// Messages cross the boundary as protocol maps ([RuntimeMessage.toMap] /
/// [RuntimeMessage.fromMap]), so the inline path exercises the same encoding
/// as the isolate and Web Worker transports.
library;

import 'dart:async';

import 'drive_worker_runtime.dart';
import 'runtime_protocol.dart';
import 'runtime_transport.dart';

/// Handles one decoded runtime request.
typedef RuntimeRequestHandler =
    Future<RuntimeResponse> Function(RuntimeRequest request);

/// Serves host calls issued by the runtime.
typedef RuntimeHostCallHandler =
    Future<RuntimeHostResult> Function(RuntimeHostCall call);

/// Same-isolate transport.
final class InlineTransport implements RuntimeTransport {
  InlineTransport({required this._onRequest});

  final RuntimeRequestHandler _onRequest;
  final _events = StreamController<RuntimeEvent>.broadcast();
  final _done = Completer<void>();
  RuntimeHostCallHandler? _hostHandler;
  int _hostCallId = 0;
  bool _closed = false;

  /// Builds the runtime-side host-call sender bound to this transport.
  RuntimeHostCallSender get hostCallSender => callHost;

  /// Builds the runtime-side event emitter bound to this transport.
  RuntimeEventEmitter get eventEmitter => emit;

  @override
  set hostHandler(RuntimeHostCallHandler? handler) => _hostHandler = handler;

  @override
  Stream<RuntimeEvent> get events => _events.stream;

  @override
  Future<void> get done => _done.future;

  Map<String, Object?> _wire(RuntimeMessage message) {
    // Encode and decode so both directions validate the protocol envelope.
    final map = message.toMap();
    return Map<String, Object?>.from(map);
  }

  @override
  Future<RuntimeResponse> send(RuntimeRequest request) async {
    if (_closed) {
      return RuntimeResponse.failure(
        id: request.id,
        error: const RuntimeError(
          code: 'workerCrashed',
          message: 'inline runtime transport is closed',
        ),
      );
    }
    final decoded = RuntimeMessage.fromMap(_wire(request));
    if (decoded is! RuntimeRequest) {
      throw StateError('expected request');
    }
    final response = await _onRequest(decoded);
    final back = RuntimeMessage.fromMap(_wire(response));
    if (back is! RuntimeResponse) throw StateError('expected response');
    return back;
  }

  /// Runtime → host call.
  Future<RuntimeHostResult> callHost(RuntimeHostCall call) async {
    final handler = _hostHandler;
    if (_closed || handler == null) {
      return RuntimeHostResult.failure(
        id: call.id,
        error: const RuntimeError(
          code: 'unsupported',
          message: 'no host handler for runtime host calls',
        ),
      );
    }
    final decoded = RuntimeMessage.fromMap(_wire(call));
    if (decoded is! RuntimeHostCall) throw StateError('expected host call');
    final assigned = RuntimeHostCall(
      id: ++_hostCallId,
      service: decoded.service,
      method: decoded.method,
      args: decoded.args,
    );
    final result = await handler(assigned);
    final back = RuntimeMessage.fromMap(
      _wire(
        result.isOk
            ? RuntimeHostResult.ok(id: call.id, result: result.result)
            : RuntimeHostResult.failure(id: call.id, error: result.error!),
      ),
    );
    if (back is! RuntimeHostResult) throw StateError('expected host result');
    return back;
  }

  /// Runtime → host event.
  void emit(RuntimeEvent event) {
    if (_closed || _events.isClosed) return;
    final decoded = RuntimeMessage.fromMap(_wire(event));
    if (decoded is RuntimeEvent) _events.add(decoded);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_done.isCompleted) _done.complete();
    await _events.close();
  }
}

/// Routes host calls from the runtime to the provider, token and file
/// handlers registered by the host.
final class DriveRuntimeHostRouter {
  DriveRuntimeHostRouter({this.provider, this.files, this.token});

  final DriveProviderHostHandler? provider;
  final FileEnvHostHandler? files;
  final Future<RuntimeHostResult> Function(RuntimeHostCall call)? token;

  Future<RuntimeHostResult> handle(RuntimeHostCall call) async {
    switch (call.service) {
      case RuntimeHostService.driveProvider:
        final handler = provider;
        if (handler != null) return handler.handle(call);
      case RuntimeHostService.fileEnv:
        final handler = files;
        if (handler != null) return handler.handle(call);
      case RuntimeHostService.token:
        final handler = token;
        if (handler != null) return handler(call);
      case RuntimeHostService.interaction:
      case RuntimeHostService.pluginTool:
        break;
    }
    return RuntimeHostResult.failure(
      id: call.id,
      error: RuntimeError(
        code: 'unsupported',
        message: 'host service ${call.service.name} is not registered',
      ),
    );
  }
}
