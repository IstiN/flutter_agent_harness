// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Minimal WebSocket transport seam for the AIIN streaming voice protocol
/// (STT realtime + TTS stream). Implemented over `dart:io`/browser
/// WebSockets by the conditional connector, injectable for tests.
abstract interface class AiinWsConnection {
  /// Incoming text (JSON) or binary (PCM) frames.
  Stream<dynamic> get stream;

  /// Sends one text (JSON) frame.
  void add(String message);

  /// Closes the socket.
  Future<void> close();
}

/// Opens an AIIN voice WebSocket. [headers] carry auth on IO platforms;
/// browsers fall back to the `token` query parameter the URL already has.
typedef AiinWsConnector =
    Future<AiinWsConnection> Function(Uri uri, {Map<String, String>? headers});
