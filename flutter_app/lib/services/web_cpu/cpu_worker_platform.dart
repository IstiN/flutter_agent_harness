// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Browser/stub factory for the trusted CPU worker. Non-browser builds use the
/// codec's deterministic local path without trying to spawn an isolate.
export 'cpu_worker_stub.dart' if (dart.library.html) 'cpu_worker_web.dart';
