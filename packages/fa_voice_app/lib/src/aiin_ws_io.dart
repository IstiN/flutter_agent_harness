// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'aiin_ws.dart';

/// IO/desktop/mobile connector: real WebSocket with auth headers.
Future<AiinWsConnection> connectAiinWs(
  Uri uri, {
  Map<String, String>? headers,
}) async {
  final channel = IOWebSocketChannel.connect(uri, headers: headers);
  await channel.ready;
  return _IoAiinWsConnection(channel);
}

final class _IoAiinWsConnection implements AiinWsConnection {
  _IoAiinWsConnection(this._channel);

  final WebSocketChannel _channel;

  @override
  Stream<dynamic> get stream => _channel.stream;

  @override
  void add(String message) => _channel.sink.add(message);

  @override
  Future<void> close() => _channel.sink.close();
}
