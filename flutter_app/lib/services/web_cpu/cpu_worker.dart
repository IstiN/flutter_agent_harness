// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

/// One trusted CPU worker, using the same invocation contract as the app's
/// extension runtime. Arguments and results cross the browser boundary by
/// structured clone; callers MUST NOT transfer caller-owned byte buffers.
abstract interface class CpuWorker {
  Future<Object?> invoke(
    String function,
    List<Object?> arguments, {
    required Duration timeout,
  });

  Future<void> dispose();
}

/// Starts the bundled worker. [timeout] covers both its source fetch and the
/// extension-runtime commit handshake.
typedef CpuWorkerStarter = Future<CpuWorker> Function(Duration timeout);
