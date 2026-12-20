// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:flutter_agent_harness/src/js_ext/jsr_runtime.dart';

import '../ext/ext_asset_reader_web.dart';
import '../ext/web_worker_ext_runtime.dart';
import 'cpu_worker.dart';

/// Trusted serialization worker hosted by the SAME runtime and `__ext__`
/// invoke protocol as product extensions. It is deliberately not the Drive
/// extension's worker: local/session persistence predates extension boot and
/// must also work when no extension is installed or trusted.
Future<CpuWorker> createCpuWorker(
  Duration timeout, {
  Future<String?> Function(String path)? readAsset,
}) async {
  final source = await (readAsset ?? readStagedExtAsset)(
    'fah_cpu_worker.js',
  ).timeout(timeout);
  if (source == null) {
    throw StateError('bundled CPU worker asset is unavailable');
  }
  final runtime = WebWorkerExtRuntime();
  try {
    await runtime
        .start(
          bootstrapJs: runtime.extBootstrapJs,
          mainJs: source,
          bridges: (method, args) async =>
              throw StateError('CPU worker has no host bridges'),
        )
        .timeout(timeout);
    return _ExtCpuWorker(runtime);
  } on Object {
    await runtime.dispose();
    rethrow;
  }
}

final class _ExtCpuWorker implements CpuWorker {
  _ExtCpuWorker(this._runtime);

  final JsrRuntime _runtime;

  @override
  Future<Object?> invoke(
    String function,
    List<Object?> arguments, {
    required Duration timeout,
  }) => _runtime.invoke(function, arguments, timeout: timeout);

  @override
  Future<void> dispose() => _runtime.dispose();
}
