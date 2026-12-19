// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'cpu_worker.dart';
import 'cpu_worker_platform.dart';

/// Deterministic CPU codec with a REAL browser-worker path on web and the
/// original synchronous algorithms everywhere else. Worker failure never
/// changes persisted bytes: the request falls back to the local algorithm.
///
/// The browser implementation is hosted by `WebWorkerExtRuntime`; request IDs,
/// concurrent response routing, timeouts, and termination are shared with the
/// existing generic extension runtime rather than duplicated here.
final class WebCpuCodec {
  WebCpuCodec({
    CpuWorkerStarter? workerStarter,
    Duration workerTimeout = const Duration(seconds: 10),
    Duration workerIdleTimeout = const Duration(seconds: 30),
    int base64Threshold = defaultBase64Threshold,
    int jsonThreshold = defaultJsonThreshold,
  }) : _workerStarter = workerStarter ?? createCpuWorker,
       _workerTimeout = workerTimeout,
       _workerIdleTimeout = workerIdleTimeout,
       _base64Threshold = base64Threshold,
       _jsonThreshold = jsonThreshold {
    if (_workerTimeout <= Duration.zero) {
      throw ArgumentError.value(workerTimeout, 'workerTimeout');
    }
    if (_workerIdleTimeout < Duration.zero) {
      throw ArgumentError.value(workerIdleTimeout, 'workerIdleTimeout');
    }
    if (_base64Threshold < 0 || _jsonThreshold < 0) {
      throw ArgumentError('codec thresholds must be non-negative');
    }
  }

  /// Below these estimated input sizes, structured-clone + worker startup
  /// costs more than the encoding work. Full-tree batches use their TOTAL
  /// byte count so many medium files still take one worker trip.
  static const defaultBase64Threshold = 64 * 1024;
  static const defaultJsonThreshold = 32 * 1024;

  static const _base64Function = '__fahCpuBase64';
  static const _base64BatchFunction = '__fahCpuBase64Batch';
  static const _jsonFunction = '__fahCpuJson';

  final CpuWorkerStarter _workerStarter;
  final Duration _workerTimeout;
  final Duration _workerIdleTimeout;
  final int _base64Threshold;
  final int _jsonThreshold;

  Future<CpuWorker>? _worker;
  Timer? _idleTimer;
  int _inFlight = 0;
  bool _workerDisabled = false;
  bool _disposed = false;

  Future<String> encodeBase64(Uint8List bytes) {
    String local() => base64Encode(bytes);
    if (bytes.length < _base64Threshold) return Future.sync(local);
    return _offload<String>(
      _base64Function,
      [bytes],
      local,
      (raw) => raw is String ? raw : null,
    );
  }

  /// Encodes a whole-tree batch in one request. The input views are never
  /// transferred, so their buffers cannot be detached from the caller.
  Future<List<String>> encodeBase64Batch(List<Uint8List> buffers) {
    List<String> local() => [for (final bytes in buffers) base64Encode(bytes)];
    var total = 0;
    for (final bytes in buffers) {
      total += bytes.length;
      if (total >= _base64Threshold) break;
    }
    if (total < _base64Threshold) return Future.sync(local);
    return _offload<List<String>>(_base64BatchFunction, [buffers], local, (
      raw,
    ) {
      if (raw is! List || raw.length != buffers.length) return null;
      final result = <String>[];
      for (final value in raw) {
        if (value is! String) return null;
        result.add(value);
      }
      return result;
    });
  }

  /// JSON strings are escaped by the worker. Numbers are converted to their
  /// exact Dart JSON lexemes BEFORE interop, avoiding JS Number precision and
  /// formatting drift (`2^53`, `-0.0`, integral doubles, exponent spelling).
  Future<String> encodeJson(Object? value) {
    String plainLocal() => jsonEncode(_base64ByteValues(value));
    final _JsonBudget budget;
    final bool large;
    try {
      budget = _JsonBudget(_jsonThreshold);
      large = budget.exceeds(value);
    } on Object {
      return Future.sync(plainLocal);
    }
    String local() =>
        jsonEncode(large || budget.hasBytes ? _base64ByteValues(value) : value);
    if (!large) return Future.sync(local);
    final Object? prepared;
    try {
      prepared = _prepareJson(value);
    } on Object {
      // Preserve jsonEncode's own support/errors for custom toJson values.
      return Future.sync(local);
    }
    return _offload<String>(
      _jsonFunction,
      [prepared],
      local,
      (raw) => raw is String ? raw : null,
    );
  }

  Future<T> _offload<T>(
    String function,
    List<Object?> arguments,
    T Function() local,
    T? Function(Object? raw) convert,
  ) async {
    if (_workerDisabled || _disposed) return local();
    _idleTimer?.cancel();
    _inFlight++;
    try {
      final worker = await (_worker ??= _workerStarter(_workerTimeout));
      if (_disposed) return local();
      final raw = await worker.invoke(
        function,
        arguments,
        timeout: _workerTimeout,
      );
      return convert(raw) ?? (throw StateError('invalid CPU worker response'));
    } on Object {
      // Unsupported Worker, a missing asset, script/error responses, bad
      // response shapes, and timeouts all have the exact same local result.
      // Disable this codec's worker after a failure rather than repeatedly
      // stalling every persistence pass on a broken runtime.
      await _disableWorker();
      return local();
    } finally {
      _inFlight--;
      _scheduleIdleDisposal();
    }
  }

  Future<void> _disableWorker() async {
    _workerDisabled = true;
    final worker = _worker;
    _worker = null;
    if (worker == null) return;
    try {
      await (await worker).dispose();
    } on Object {
      // A failed start has no live worker; termination itself is best effort.
    }
  }

  void _scheduleIdleDisposal() {
    if (_inFlight != 0 ||
        _disposed ||
        _worker == null ||
        _workerIdleTimeout == Duration.zero) {
      if (_inFlight == 0 && _workerIdleTimeout == Duration.zero) {
        unawaited(_disposeIdleWorker());
      }
      return;
    }
    _idleTimer = Timer(_workerIdleTimeout, () {
      if (_inFlight == 0) unawaited(_disposeIdleWorker());
    });
  }

  Future<void> _disposeIdleWorker() async {
    if (_inFlight != 0 || _disposed) return;
    final worker = _worker;
    _worker = null;
    if (worker == null) return;
    try {
      await (await worker).dispose();
    } on Object {
      // Idle cleanup is best effort and never affects persistence results.
    }
  }

  /// Terminates the worker and cancels idle cleanup. Later codec calls remain
  /// deterministic local calls, which keeps best-effort unload flush safe.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _idleTimer?.cancel();
    final worker = _worker;
    _worker = null;
    if (worker == null) return;
    try {
      await (await worker).dispose();
    } on Object {
      // Disposal is idempotent, including after a failed worker start.
    }
  }
}

/// A capped size walk: it stops as soon as the worker threshold is crossed and
/// therefore never serializes the payload merely to decide where to encode it.
final class _JsonBudget {
  _JsonBudget(this.remaining);

  int remaining;
  bool hasBytes = false;
  final Set<Object> _active = Set.identity();

  bool exceeds(Object? value) {
    _visit(value);
    return remaining < 0;
  }

  void _visit(Object? value) {
    if (remaining < 0) return;
    // Keep this as a type test before List: DDC's switch-pattern lowering can
    // otherwise select List<int> for a native Uint8Array.
    if (value is Uint8List) {
      hasBytes = true;
      remaining -= ((value.length + 2) ~/ 3) * 4 + 2;
      return;
    }
    switch (value) {
      case null || bool():
        remaining -= 4;
      case String text:
        remaining -= text.length + 2;
      case num():
        remaining -= 12;
      case List list:
        _visitList(list);
      case Map map:
        _visitMap(map);
      default:
        throw FormatException('not a plain JSON value: ${value.runtimeType}');
    }
  }

  void _visitList(List list) {
    _enter(list);
    remaining -= 2;
    for (final item in list) {
      _visit(item);
      if (remaining < 0) break;
    }
    _active.remove(list);
  }

  void _visitMap(Map map) {
    _enter(map);
    remaining -= 2;
    for (final entry in map.entries) {
      final key = entry.key;
      if (key is! String) throw const FormatException('non-string JSON key');
      remaining -= key.length + 3;
      _visit(entry.value);
      if (remaining < 0) break;
    }
    _active.remove(map);
  }

  void _enter(Object value) {
    if (!_active.add(value)) throw const FormatException('cyclic JSON value');
  }
}

Object? _prepareJson(Object? value) {
  if (value is Uint8List) return {'b': value};
  switch (value) {
    case null || bool() || String():
      return value;
    case num number:
      return {'n': jsonEncode(number)};
    case List list:
      return {
        'l': [for (final item in list) _prepareJson(item)],
      };
    case Map map:
      return {
        'm': [
          for (final entry in map.entries)
            [entry.key as String, _prepareJson(entry.value)],
        ],
      };
    default:
      throw const FormatException('not a plain JSON value');
  }
}

Object? _base64ByteValues(Object? value) {
  if (value is Uint8List) return base64Encode(value);
  switch (value) {
    case List list:
      return [for (final item in list) _base64ByteValues(item)];
    case Map map:
      return {
        for (final entry in map.entries)
          entry.key: _base64ByteValues(entry.value),
      };
    default:
      return value;
  }
}
