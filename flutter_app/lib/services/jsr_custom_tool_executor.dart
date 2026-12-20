// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Lazy JSR executor for one product-owned custom tool. The bundled module
/// exports `globalThis.customToolExecute(args)`; host auth is attached only
/// by Dart for the configured host origin and never enters JS arguments.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:js_widget_runtime/js_widget_runtime.dart';

import 'package:fa/apps/js_fetch_http.dart';
import 'package:fa/boot/host_session_adoption.dart';

typedef CustomToolSourceLoader = Future<String> Function(String path);

const _customToolBootstrap = r'''
jsr.onEvent(function(actionId, payload) {
  if (actionId !== 'customTool.execute') return;
  Promise.resolve().then(function() {
    if (typeof globalThis.customToolExecute !== 'function') {
      throw new Error('customToolExecute(args) is not exported');
    }
    return globalThis.customToolExecute(payload.arguments || {});
  }).then(function(result) {
    return jsr.hostCall('customTool.resolve', {
      callId: payload.callId,
      result: result === undefined ? null : result
    });
  }, function(error) {
    return jsr.hostCall('customTool.resolve', {
      callId: payload.callId,
      error: String(error && error.message ? error.message : error)
    });
  });
});
''';

final class JsrCustomToolExecutor {
  JsrCustomToolExecutor({
    required this.productConfig,
    required this.toolConfig,
    CustomToolSourceLoader? sourceLoader,
    http.Client? client,
  }) : _sourceLoader = sourceLoader ?? rootBundle.loadString,
       _client = client;

  final FaProductConfig productConfig;
  final CustomToolConfig toolConfig;
  final CustomToolSourceLoader _sourceLoader;
  final http.Client? _client;

  JsWidgetEngine? _engine;
  Future<void>? _starting;
  void Function(String id, dynamic value)? _resolve;
  final _pending = <int, Completer<Object?>>{};
  var _nextCallId = 0;
  var _disposed = false;

  Future<Object?> execute(
    Map<String, dynamic> arguments,
    CancelToken? cancelToken,
  ) async {
    if (_disposed) throw StateError('custom tool is disposed');
    await _ensureStarted();
    final callId = ++_nextCallId;
    final completer = Completer<Object?>();
    _pending[callId] = completer;
    try {
      await _engine!.callEvent('customTool.execute', {
        'callId': callId,
        'arguments': arguments,
      });
    } on Object {
      _pending.remove(callId);
      rethrow;
    }
    return cancellable(cancelToken, () {
      return completer.future.timeout(
        const Duration(seconds: 120),
        onTimeout: () =>
            throw TimeoutException('custom tool timed out after 120s'),
      );
    }).whenComplete(() => _pending.remove(callId));
  }

  Future<void> _ensureStarted() {
    final live = _starting;
    if (live != null) return live;
    final future = _start();
    _starting = future;
    return future;
  }

  Future<void> _start() async {
    final engine = JsWidgetEngine(
      config: JsRuntimeConfig(
        widgetId: 'custom_tool_${toolConfig.name}',
        hostBootstrapJs: _customToolBootstrap,
        onRender: (_) {},
        onSetTitle: (_) {},
        onStorageUpdate: (_) {},
        isPermissionAllowed: (_) => true,
        onResolveReady: (resolve) => _resolve = resolve,
        fetchHandler: _fetch,
        onHostCall: _hostCall,
      ),
    );
    _engine = engine;
    try {
      await engine.run(await _sourceLoader(toolConfig.module));
    } on Object {
      _starting = null;
      _engine = null;
      await engine.dispose();
      rethrow;
    }
  }

  Future<void> _fetch(
    String id,
    String url,
    String method,
    Map<String, String> headers, [
    String? body,
  ]) async {
    try {
      final uri = Uri.parse(url);
      final response = await fetchResponseViaHttp(
        uri,
        method,
        withAdoptedHostSessionAuth(
          productConfig: productConfig,
          requestUrl: uri,
          headers: headers,
          allowed: true,
        ),
        body,
        _client,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final detail = response.body.length > 1000
            ? response.body.substring(0, 1000)
            : response.body;
        _resolve?.call(id, {'__error': 'HTTP ${response.statusCode}: $detail'});
        return;
      }
      final contentType = response.headers['content-type'] ?? '';
      final bodyStart = response.body.trimLeft();
      if (contentType.contains('json') ||
          bodyStart.startsWith('{') ||
          bodyStart.startsWith('[')) {
        _resolve?.call(id, jsonDecode(response.body));
      } else {
        if (response.bodyBytes.length > 20 * 1024 * 1024) {
          throw StateError('binary model response exceeds 20 MiB');
        }
        _resolve?.call(id, {
          '__binary': true,
          'mime': contentType,
          'data': base64Encode(response.bodyBytes),
        });
      }
    } on Object catch (error) {
      _resolve?.call(id, {'__error': error.toString()});
    }
  }

  Future<Object?> _hostCall(String name, Map<String, dynamic> args) async {
    if (name != 'customTool.resolve') {
      throw UnsupportedError('custom tool hostCall: $name');
    }
    final callId = args['callId'];
    final pending = callId is int ? _pending.remove(callId) : null;
    if (pending == null || pending.isCompleted) return false;
    final error = args['error'];
    if (error is String && error.isNotEmpty) {
      pending.completeError(StateError(error));
    } else {
      pending.complete(args['result']);
    }
    return true;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final pending in _pending.values) {
      if (!pending.isCompleted) {
        pending.completeError(StateError('custom tool disposed'));
      }
    }
    _pending.clear();
    final engine = _engine;
    _engine = null;
    _starting = null;
    if (engine != null) await engine.dispose();
  }
}
