// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:html' as html;
import 'dart:typed_data';

import 'package:fa/sandbox/sandbox_pip.dart';
import 'package:fa/sandbox/web_interpreters_urls.dart'
    show InterpreterAssets, interpreterAssets;

/// Result of running a snippet in a browser-hosted interpreter.
typedef InterpreterResult = ({bool available, String stdout, String stderr});

/// Result of running SQL statements in the browser-hosted sql.js engine.
/// [dbBytes] carries the exported database back to the caller so it can be
/// persisted (sql.js keeps the database in memory only).
typedef SqliteRunResult = ({
  bool available,
  String stdout,
  String stderr,
  Uint8List? dbBytes,
});

/// Result of a `pip` run through the browser-hosted micropip.
typedef PipInterpreterResult = ({
  bool available,
  String stdout,
  String stderr,
  int exitCode,
});

/// Browser-hosted Python (pyodide) and JavaScript (quickjs-emscripten)
/// interpreters for the web sandbox — executed inside a dedicated Web
/// Worker, NEVER on the page's main thread.
///
/// The worker is not an optimization: pyodide runs synchronously in
/// whatever thread owns it, so a single `time.sleep(60)` (a subagent asked
/// to "sleep 60 seconds" does exactly that) froze the whole app — UI,
/// timers, drive sync, streaming — for the full minute when the engine ran
/// on the main thread. One lazily-created worker hosts all three engines;
/// every call is a JSON postMessage round-trip, so the main thread stays
/// responsive while an interpreter runs.
class WebInterpreters {
  /// Engine script URLs for this build (CDN on the hosted web / Office
  /// builds, package-local vendor dir in the extension build — gh-1630).
  static InterpreterAssets get _assets => interpreterAssets();

  static html.Worker? _worker;
  static int _nextId = 1;
  static final Map<int, Completer<Map<String, dynamic>>> _pending = {};

  /// Resolves package-relative asset paths against the page base: a worker
  /// created from a blob: URL cannot resolve `../../vendor/...` itself
  /// (absolute CDN URLs pass through unchanged).
  static String _absolute(String url) {
    final base = html.document.baseUri;
    if (base == null || base.isEmpty) return url;
    try {
      return Uri.parse(base).resolve(url).toString();
    } catch (_) {
      return url;
    }
  }

  static html.Worker _ensureWorker() {
    final existing = _worker;
    if (existing != null) return existing;
    final assets = _assets;
    final source = _workerSource
        .replaceAll('__QJS_SCRIPT__', _absolute(assets.quickJsScript))
        .replaceAll('__PYODIDE_SCRIPT__', _absolute(assets.pyodideScript))
        .replaceAll('__PYODIDE_INDEX_URL__', _absolute(assets.pyodideIndex))
        .replaceAll('__SQLJS_SCRIPT__', _absolute(assets.sqlJsScript))
        .replaceAll('__SQLJS_DIST_BASE__', _absolute(assets.sqlJsDist));
    final blob = html.Blob([source], 'text/javascript');
    final url = html.Url.createObjectUrlFromBlob(blob);
    final worker = html.Worker(url);
    worker.onMessage.listen((event) {
      final raw = event.data;
      if (raw is! String) return;
      final Map<String, dynamic> message;
      try {
        message = jsonDecode(raw) as Map<String, dynamic>;
      } catch (_) {
        return;
      }
      final id = (message['id'] as num?)?.toInt();
      if (id == null) return;
      final completer = _pending.remove(id);
      if (completer == null) return;
      if (message['ok'] == true) {
        try {
          final result = message['result'];
          completer.complete(
            result is String
                ? (jsonDecode(result) as Map<String, dynamic>)
                : <String, dynamic>{},
          );
        } catch (error) {
          completer.completeError(StateError('$error'));
        }
      } else {
        completer.completeError(StateError('${message['error']}'));
      }
    });
    worker.onError.listen((_) {
      _failPending('interpreter worker crashed');
      _worker = null;
      try {
        worker.terminate();
      } catch (_) {}
    });
    _worker = worker;
    return worker;
  }

  static void _failPending(String reason) {
    final pending = List.of(_pending.values);
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.completeError(StateError(reason));
      }
    }
  }

  static Future<Map<String, dynamic>> _call(Map<String, Object?> message) {
    final worker = _ensureWorker();
    final id = _nextId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    worker.postMessage(jsonEncode({...message, 'id': id}));
    return completer.future;
  }

  /// Runs QuickJS [code] (console.log/error/warn captured into stdout).
  static Future<InterpreterResult> runQjs(String code) async {
    try {
      final result = await _call({'kind': 'qjs', 'code': code});
      final error = result['error'] as String?;
      return (
        available: true,
        stdout: (result['stdout'] as String?) ?? '',
        stderr: error ?? '',
      );
    } catch (e) {
      return (available: false, stdout: '', stderr: '$e');
    }
  }

  /// Runs Python [code] (print/tracebacks captured).
  static Future<InterpreterResult> runPython(String code) async {
    try {
      final result = await _call({'kind': 'py', 'code': code});
      final error = result['error'] as String?;
      final stderr = (result['stderr'] as String?) ?? '';
      return (
        available: true,
        stdout: (result['stdout'] as String?) ?? '',
        stderr: error != null ? '$stderr$error' : stderr,
      );
    } catch (e) {
      return (available: false, stdout: '', stderr: '$e');
    }
  }

  /// Runs `pip` [args] through pyodide's micropip. Usage errors are
  /// short-circuited in pure Dart before pyodide (and the CDN) is touched;
  /// real subcommands load pyodide lazily inside the runner closure.
  static Future<PipInterpreterResult> runPip(List<String> args) async {
    try {
      final result = await runMicropipPip(args, (code) async {
        final r = await _call({'kind': 'pip', 'code': code});
        return (
          stdout: (r['stdout'] as String?) ?? '',
          stderr: (r['stderr'] as String?) ?? '',
          error: r['error'] as String?,
        );
      });
      return (
        available: true,
        stdout: result.stdout,
        stderr: result.stderr,
        exitCode: result.exitCode,
      );
    } catch (e) {
      return (available: false, stdout: '', stderr: '$e', exitCode: 127);
    }
  }

  /// QuickJS version string, or null when the engine cannot load.
  static Future<String?> qjsVersion() async {
    final result = await runQjs(
      'console.log(JSON.stringify({ engine: "quickjs" }))',
    );
    return result.available ? 'quickjs-ng (emscripten)' : null;
  }

  /// Python version string, or null when the engine cannot load.
  static Future<String?> pythonVersion() async {
    final result = await runPython('import sys; print(sys.version)');
    return result.available ? result.stdout.trim() : null;
  }

  /// Runs [sql] against [dbBytes] (or a fresh in-memory database when null)
  /// via sql.js. Rows are returned `|`-separated like the sqlite3 CLI list
  /// mode; the re-exported database bytes come back in [SqliteRunResult].
  static Future<SqliteRunResult> runSqlite(
    String sql,
    Uint8List? dbBytes,
  ) async {
    try {
      final payload = jsonEncode({
        'sql': sql,
        if (dbBytes != null) 'dbBase64': base64Encode(dbBytes),
      });
      final result = await _call({'kind': 'sql', 'payload': payload});
      final error = result['error'] as String?;
      final exported = result['dbBase64'] as String?;
      return (
        available: true,
        stdout: (result['stdout'] as String?) ?? '',
        stderr: error ?? '',
        dbBytes: exported != null ? base64Decode(exported) : null,
      );
    } catch (e) {
      return (available: false, stdout: '', stderr: '$e', dbBytes: null);
    }
  }

  /// SQLite version string, or null when the engine cannot load.
  static Future<String?> sqliteVersion() async {
    final result = await runSqlite('select sqlite_version();', null);
    if (!result.available || result.stderr.isNotEmpty) return null;
    return result.stdout.trim();
  }

  /// The worker script: lazily importScripts the engines (CDN in hosted
  /// builds, package-local vendor files in the extension build) and runs
  /// one snippet per message. Payloads are JSON strings both ways — the
  /// structured-clone edge never has to agree on a JS object shape.
  static const _workerSource = r''''use strict';
var __loaded = {};
function __load(key, url) {
  if (!__loaded[key]) {
    __loaded[key] = new Promise(function(resolve, reject) {
      try { importScripts(url); resolve(); } catch (e) { reject(e); }
    });
  }
  return __loaded[key];
}
var __qjsPromise = null, __qjsCtx = null, __qjsOut = [], __qjsPrint = null;
function __runQjs(code) {
  return __load('qjs', '__QJS_SCRIPT__').then(function() {
    if (!__qjsPromise) {
      var g = globalThis.QJS || globalThis.quickjs || globalThis;
      __qjsPromise = g.getQuickJS();
    }
    return __qjsPromise;
  }).then(function(qjs) {
    if (!__qjsCtx) {
      var ctx = qjs.newContext ? qjs.newContext() : qjs;
      __qjsCtx = ctx;
      __qjsOut = [];
      __qjsPrint = ctx.newFunction('__fahQjsPrint', function() {
        var parts = [];
        for (var i = 0; i < arguments.length; i++) {
          var v = arguments[i];
          if (v && typeof v === 'object') { try { v = ctx.dump(v); } catch (e) {} }
          parts.push(String(v));
        }
        __qjsOut.push(parts.join(' '));
      });
      ctx.setProp(ctx.global, '__fahQjsPrint', __qjsPrint);
    }
    var ctx = __qjsCtx;
    __qjsOut = [];
    var error = null;
    try {
      var result = ctx.evalCode('var console = { log: function() { __fahQjsPrint.apply(null, arguments); }, error: function() { __fahQjsPrint.apply(null, arguments); }, warn: function() { __fahQjsPrint.apply(null, arguments); } };\n' + code);
      if (result && result.error) {
        var dumped = ctx.dump(result.error);
        if (dumped && typeof dumped === 'object') {
          error = String(dumped.name || 'Error') + ': ' + String(dumped.message || dumped) + (dumped.stack ? '\n' + dumped.stack : '');
        } else { error = String(dumped); }
        if (result.error.dispose) result.error.dispose();
      }
      if (result && result.value && result.value.dispose) result.value.dispose();
    } catch (e) { error = String((e && e.stack) || e); }
    return JSON.stringify({ stdout: __qjsOut.join('\n'), error: error });
  });
}
var __pyPromise = null;
function __runPy(code) {
  return __load('pyodide', '__PYODIDE_SCRIPT__').then(function() {
    if (!__pyPromise) __pyPromise = loadPyodide({ indexURL: '__PYODIDE_INDEX_URL__' });
    return __pyPromise;
  }).then(function(py) {
    var out = [], err = [], error = null;
    py.setStdout({ batched: function(s) { out.push(s); } });
    py.setStderr({ batched: function(s) { err.push(s); } });
    try { py.runPython(code); } catch (e) { error = String((e && e.message) || e); }
    return JSON.stringify({ stdout: out.join('\n'), stderr: err.join('\n'), error: error });
  });
}

function __runPip(code) {
  return __load('pyodide', '__PYODIDE_SCRIPT__').then(function() {
    if (!__pyPromise) __pyPromise = loadPyodide({ indexURL: '__PYODIDE_INDEX_URL__' });
    return __pyPromise;
  }).then(function(py) {
    return py.loadPackage('micropip').then(function() {
      var out = [], err = [];
      py.setStdout({ batched: function(s) { out.push(s); } });
      py.setStderr({ batched: function(s) { err.push(s); } });
      return py.runPythonAsync(code).then(function() {
        return JSON.stringify({ stdout: out.join('\n'), stderr: err.join('\n'), error: null });
      }, function(e) {
        return JSON.stringify({ stdout: out.join('\n'), stderr: err.join('\n'), error: String((e && e.message) || e) });
      });
    }, function(e) {
      return JSON.stringify({ stdout: '', stderr: '', error: 'failed to load micropip: ' + String((e && e.message) || e) });
    });
  });
}
var __sqlPromise = null;
function __runSql(payloadJson) {
  var payload = JSON.parse(payloadJson);
  return __load('sqljs', '__SQLJS_SCRIPT__').then(function() {
    if (!__sqlPromise) __sqlPromise = initSqlJs({ locateFile: function(file) { return '__SQLJS_DIST_BASE__' + file; } });
    return __sqlPromise;
  }).then(function(SQL) {
    var db = new SQL.Database(); var out = []; var error = null;
    try {
      var results = db.exec(payload.sql);
      for (var r = 0; r < results.length; r++) {
        var res = results[r];
        for (var v = 0; v < res.values.length; v++) {
          out.push(res.values[v].map(function(x) { return x === null || x === undefined ? '' : String(x); }).join('|'));
        }
      }
    } catch (e) { error = String((e && e.message) || e); }
    try { db.close(); } catch (e) {}
    return JSON.stringify({ stdout: out.join('\n'), error: error });
  });
}
self.onmessage = function(ev) {
  var m = JSON.parse(ev.data);
  var task;
  if (m.kind === 'qjs') task = __runQjs(m.code);
  else if (m.kind === 'py') task = __runPy(m.code);
  else if (m.kind === 'pip') task = __runPip(m.code);
  else if (m.kind === 'sql') task = __runSql(m.payload);
  else task = Promise.reject(new Error('unknown kind ' + m.kind));
  task.then(function(result) { self.postMessage(JSON.stringify({ id: m.id, ok: true, result: result })); },
    function(e) { self.postMessage(JSON.stringify({ id: m.id, ok: false, error: String((e && e.message) || e) })); });
};
''';
}
