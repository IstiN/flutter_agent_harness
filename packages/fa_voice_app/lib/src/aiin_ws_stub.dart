// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'aiin_ws.dart';

/// Stub for platforms without a WebSocket implementation.
Future<AiinWsConnection> connectAiinWs(
  Uri uri, {
  Map<String, String>? headers,
}) async {
  throw UnsupportedError('AIIN voice WebSockets are unavailable on this host');
}
