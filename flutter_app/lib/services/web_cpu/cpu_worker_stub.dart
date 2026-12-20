// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'cpu_worker.dart';

/// Stock non-web fallback: no worker is constructed and the codec remains
/// entirely local (in particular, this is NOT a Dart isolate/compute claim).
Future<CpuWorker> createCpuWorker(
  Duration timeout, {
  Future<String?> Function(String path)? readAsset,
}) async {
  throw UnsupportedError('browser CPU workers require a web build');
}
