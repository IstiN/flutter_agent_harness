// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Web build of the web-worker extension engine (compiled only where
/// `dart.library.html` holds; see `web_worker_ext_runtime.dart`): one
/// `package:web` `Worker` per extension, fed the post-message bootstrap + the extension
/// source as a single blob script, talking the `{'__ext__': msg}` envelope
/// protocol from `kExtTransportPostMessageJs`.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter_agent_harness/src/js_ext/ext_bootstrap_js.dart';
import 'package:flutter_agent_harness/src/js_ext/ext_protocol.dart';
import 'package:flutter_agent_harness/src/js_ext/jsr_runtime.dart';
import 'package:web/web.dart' as web;

/// Per-extension worker engine for web builds. The worker script is
/// `bootstrapJs` (post-message transport + shared core) followed by the
/// extension `mainJs` in a try/catch that reports top-level throws as
/// `{fatal}` messages.
final class WebWorkerExtRuntime implements JsrRuntime, ExtRuntimeBootstrap {
  @override
  String get engineId => 'web-worker';

  /// The engine-owned bootstrap (gh-2615): this engine needs the
  /// POST-MESSAGE transport — a browser `Worker` has no flutter_js
  /// `sendMessage` global, and the send-message composition the host is
  /// configured with by default throws during script evaluation, killing
  /// every product extension before `__extCommit` could ever run.
  @override
  String get extBootstrapJs => kExtBootstrapWebWorkerJs;

  web.Worker? _worker;
  String? _objectUrl;
  ExtBridgeHandler? _bridges;
  final Map<int, Completer<Object?>> _pending = {};
  int _nextInvokeId = 0;
  bool _disposed = false;

  /// Budget for the commit handshake in [start]; a worker that never
  /// finishes bootstrapping is terminated.
  static const Duration _startTimeout = Duration(seconds: 30);

  @override
  Future<void> start({
    required String bootstrapJs,
    required String mainJs,
    required ExtBridgeHandler bridges,
  }) async {
    if (_disposed) throw StateError('runtime disposed');
    _bridges = bridges;
    // One-shot script: workers cannot be evaluated into incrementally, so
    // bootstrap and main.js share the blob (deviation from the two-eval
    // adapter recipe — documented in the contract, section 7 note).
    final script =
        '$bootstrapJs\n;(function(){try{\n$mainJs\n}catch(e){'
        'postMessage({__ext__:{fatal:String(e && e.message || e)}});}})();\n';
    final web.Worker worker;
    try {
      final blob = web.Blob(
        [script.toJS].toJS,
        web.BlobPropertyBag(type: 'text/javascript'),
      );
      final url = web.URL.createObjectURL(blob);
      worker = web.Worker(url.toJS);
      _objectUrl = url; // revoke on dispose — the fetch may race a revoke
    } catch (error) {
      throw ExtEngineUnavailableException(
        'could not spawn extension worker: $error',
      );
    }
    _worker = worker;
    worker.onmessage = ((web.MessageEvent event) {
      _onWorkerEvent(event.data.dartify());
    }).toJS;
    worker.onerror = ((web.Event error) {
      _failAll('worker error');
    }).toJS;
    // Contract section 4: start resolves only after __extCommit returned the
    // registration payload. Worker message events queue until the initial
    // script finishes evaluating, so posting before "ready" is safe.
    await invoke(ExtJsGlobals.commit, const [], timeout: _startTimeout);
  }

  @override
  Future<Object?> invoke(
    String fn,
    List<Object?> args, {
    Duration? timeout,
  }) async {
    if (_disposed) throw StateError('runtime disposed');
    final id = ++_nextInvokeId;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _post({'invoke': id, 'fn': fn, 'args': args});
    try {
      return await completer.future.timeout(
        timeout ?? _startTimeout,
        onTimeout: () {
          // No interrupt for a wedged worker — terminate it (this engine
          // only; other extensions are separate workers).
          dispose();
          throw TimeoutException(
            'web extension worker did not answer $fn within $timeout',
            timeout,
          );
        },
      );
    } finally {
      _pending.remove(id);
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final completer in List.of(_pending.values)) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('runtime disposed'));
      }
    }
    _pending.clear();
    try {
      _worker?.onmessage = null;
      _worker?.onerror = null;
      _worker?.terminate();
    } catch (_) {}
    _worker = null;
    final url = _objectUrl;
    _objectUrl = null;
    if (url != null) {
      try {
        web.URL.revokeObjectURL(url);
      } catch (_) {}
    }
  }

  /// Routes one structured-cloned worker message after `dartify` converts
  /// its plain JS maps/lists: `{fatal}`, `{invoke}` reply, or `{seq}` bridge
  /// request.
  void _onWorkerEvent(Object? data) {
    if (data is! Map) return;
    final message = data['__ext__'];
    if (message is! Map) return;
    if (message['fatal'] is String) {
      _failAll('extension fatal: ${message['fatal']}');
      return;
    }
    if (message.containsKey('invoke')) {
      final completer = _pending.remove(message['invoke']);
      if (completer == null || completer.isCompleted) return;
      if (message['ok'] == true) {
        completer.complete(message['value']);
      } else {
        completer.completeError(
          StateError('extension invoke failed: ${message['error']}'),
        );
      }
      return;
    }
    if (message['seq'] is int) {
      unawaited(
        _onBridgeRequest(
          message['seq'] as int,
          message['method'],
          message['args'],
        ),
      );
    }
  }

  Future<void> _onBridgeRequest(int seq, dynamic method, dynamic args) async {
    Object? value;
    var ok = true;
    String? error;
    try {
      value = await _bridges!(
        method is String ? method : '',
        args is Map
            ? Map<String, dynamic>.from(args)
            : const <String, dynamic>{},
      );
    } catch (caught) {
      ok = false;
      error = '$caught';
    }
    if (_disposed) return;
    _post(
      ok
          ? {'seq': seq, 'ok': true, 'value': value}
          : {'seq': seq, 'ok': false, 'error': error},
    );
  }

  void _post(Map<String, dynamic> message) {
    try {
      // No transfer list: typed arrays in generic invokes are structured
      // cloned, never detached from their caller-owned Dart buffers.
      _worker?.postMessage(_workerJsValue({'__ext__': message}));
    } catch (_) {}
  }

  void _failAll(String message) {
    for (final completer in List.of(_pending.values)) {
      if (!completer.isCompleted) {
        completer.completeError(ExtProtocolException(message));
      }
    }
    _pending.clear();
  }
}

/// DDC's recursive `jsify()` treats a nested Uint8List as an Iterable and
/// emits a JS Array. Externalize bytes explicitly so the worker receives a
/// real Uint8Array; postMessage then structured-clones it WITHOUT transfer.
JSAny? _workerJsValue(Object? value) {
  if (value is Uint8List) return value.toJS;
  if (value is Map) {
    return {
      for (final entry in value.entries) entry.key: _workerJsValue(entry.value),
    }.jsify();
  }
  if (value is Iterable) {
    return [for (final item in value) _workerJsValue(item)].jsify();
  }
  return value.jsify();
}
