/// Web background transport: one Dart-compiled Web Worker
/// (`fah_drive_worker.js`, built with `dart compile js -O2`) that owns the
/// Drive sync engine and the IndexedDB Drive store.
///
/// Messages are protocol maps converted to structured-cloneable JS objects.
/// The Drive provider and the live sandbox files stay on the main thread and
/// are reached by host RPC.
///
/// Web only: import through the conditional
/// `drive_web_runtime.dart` facade.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

@JS('Worker')
extension type _JsWorker._(JSObject _) implements JSObject {
  external factory _JsWorker(String url);
  external void postMessage(JSAny? message);
  external void terminate();
  external set onmessage(JSFunction? handler);
  external set onerror(JSFunction? handler);
}

@JS('globalThis')
external JSObject get _globalThis;

/// Converts a protocol map into a plain JS object/array tree.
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

Object? _fromJs(JSAny? value) {
  final dart = value.dartify();
  return _normalize(dart);
}

/// dartify turns JS arrays into `List<Object?>` and objects into
/// `Map<Object?, Object?>`; protocol decoding expects string-keyed maps.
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

/// Host side of the Web Worker transport.
final class WebWorkerTransport implements RuntimeTransport {
  WebWorkerTransport._(this._worker);

  final _JsWorker _worker;
  final _pending = <int, Completer<RuntimeResponse>>{};
  final _events = StreamController<RuntimeEvent>.broadcast();
  final _done = Completer<void>();
  RuntimeHostCallHandler? _hostHandler;
  bool _closed = false;

  /// Starts the worker script at [scriptUrl]. Completes when the worker
  /// reports ready. Throws when the worker cannot start.
  static Future<WebWorkerTransport> start(
    String scriptUrl, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final worker = _JsWorker(scriptUrl);
    final transport = WebWorkerTransport._(worker);
    final ready = Completer<void>();
    worker.onmessage = ((JSObject event) {
      final data = _fromJs(event.getProperty('data'.toJS));
      if (data is Map && data['kind'] == 'ready') {
        if (!ready.isCompleted) ready.complete();
        return;
      }
      transport._onMessage(data);
    }).toJS;
    worker.onerror = ((JSObject event) {
      final message = event.getProperty('message'.toJS).dartify();
      if (!ready.isCompleted) {
        ready.completeError(StateError('drive worker failed: $message'));
      }
      transport._failPending('drive worker failed');
    }).toJS;
    try {
      await ready.future.timeout(timeout);
    } on Object {
      worker.terminate();
      rethrow;
    }
    return transport;
  }

  @override
  set hostHandler(RuntimeHostCallHandler? handler) => _hostHandler = handler;

  @override
  Stream<RuntimeEvent> get events => _events.stream;

  @override
  Future<void> get done => _done.future;

  void _onMessage(Object? message) {
    if (message is! Map) return;
    final RuntimeMessage decoded;
    try {
      decoded = RuntimeMessage.fromMap(message.cast<String, Object?>());
    } on Object {
      return;
    }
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
    if (!_closed) _worker.postMessage(_toJs(result.toMap()));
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
            message: 'web runtime transport is closed',
          ),
        ),
      );
    }
    final completer = Completer<RuntimeResponse>();
    _pending[request.id] = completer;
    _worker.postMessage(_toJs(request.toMap()));
    return completer.future;
  }

  /// Sends the startup config and waits until the worker has connected its
  /// host provider and built the engine.
  Future<void> startWorker(Map<String, Object?> config) async {
    if (_closed) return;
    _worker.postMessage(
      _toJs({'v': runtimeProtocolVersion, 'kind': 'start', 'id': 0, ...config}),
    );
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _worker.postMessage(
      _toJs({'v': runtimeProtocolVersion, 'kind': 'close', 'id': 0}),
    );
    _worker.terminate();
    _failPending('web runtime transport closed');
    await _events.close();
  }
}

/// Resolves [name] against the page base URL so the worker loads from the
/// deployed app directory (for example `/agent/fah_drive_worker.js`).
String driveWorkerScriptUrl(String name) {
  final document = _globalThis.getProperty('document'.toJS);
  if (document == null || document.isUndefinedOrNull) return name;
  final base = (document as JSObject).getProperty('baseURI'.toJS);
  final href = base.dartify();
  if (href is! String || href.isEmpty) return name;
  return Uri.parse(href).resolve(name).toString();
}
