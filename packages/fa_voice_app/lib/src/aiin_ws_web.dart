// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:web_socket_channel/web_socket_channel.dart';

import 'aiin_ws.dart';

/// Browser connector: WebSocket API cannot set custom headers; auth rides
/// the `token` query parameter already present in [uri].
Future<AiinWsConnection> connectAiinWs(
  Uri uri, {
  Map<String, String>? headers,
}) async {
  final channel = WebSocketChannel.connect(uri);
  await channel.ready;
  return _WebAiinWsConnection(channel);
}

final class _WebAiinWsConnection implements AiinWsConnection {
  _WebAiinWsConnection(this._channel);

  final WebSocketChannel _channel;

  @override
  Stream<dynamic> get stream => _channel.stream;

  @override
  void add(String message) => _channel.sink.add(message);

  @override
  Future<void> close() => _channel.sink.close();
}
