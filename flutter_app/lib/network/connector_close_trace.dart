// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// `upstream_close` tracing for the app's device WS (docs/dm-tracing.md).
///
/// Decorates the [ConnectorTransport] so every dialed socket is observed
/// to its end and the service gets ONE report per socket with the close
/// status the IO transport saw — `dart:io` assigns `WebSocket.closeCode`
/// and `closeReason` only when the peer's close frame arrived, null when
/// the connection died without one (the iOS background/suspend shape that
/// logs only `link lost: socket closed` today) — plus whether the stack
/// itself asked for the close and how long the link lasted. Pure
/// decoration: nothing here changes what the upstream client observes.
library;

import 'dart:async';

// ignore: implementation_imports
import 'package:flutter_agent_harness/src/network/connector/envelope.dart';
// ignore: implementation_imports
import 'package:flutter_agent_harness/src/network/connector/upstream_client.dart';

/// How one device socket ended. [code]/[reason] are the peer's close frame
/// (both null when none arrived); [closeRequested] is true when the stack
/// called [ConnectorSocket.close] before the end was observed (explicit
/// stop, reconnect teardown, handshake abort); [error] is the stream error
/// for a transport failure; [durationMs] is the link's lifetime since dial.
typedef SocketEnd = ({
  int? code,
  String? reason,
  bool closeRequested,
  Object? error,
  int durationMs,
});

/// Wraps [inner]; [onClosed] fires once per dialed socket, when it ends.
final class ConnectorCloseTracingTransport implements ConnectorTransport {
  const ConnectorCloseTracingTransport(this._inner, {required this.onClosed});

  final ConnectorTransport _inner;
  final void Function(SocketEnd end) onClosed;

  @override
  Future<ConnectorSocket> dial(Uri url, String ticket) async =>
      _CloseTracedSocket(await _inner.dial(url, ticket), onClosed);
}

final class _CloseTracedSocket implements ConnectorSocket, ConnectorCloseInfo {
  _CloseTracedSocket(this._inner, this._onClosed) {
    // The IO adapter's frames stream is broadcast: tapping it beside the
    // upstream client's own subscription sees the end even when the client
    // cancels first (its teardown cancels, THEN calls close()).
    if (_inner.frames.isBroadcast) {
      _tap = _inner.frames.listen(
        (_) {},
        onDone: _ended,
        onError: (Object error) => _ended(error: error),
        cancelOnError: true,
      );
    }
  }

  final ConnectorSocket _inner;
  final void Function(SocketEnd end) _onClosed;
  final DateTime _openedAt = DateTime.now();
  StreamSubscription<NetworkEnvelope>? _tap;
  var _closeRequested = false;
  var _reported = false;

  @override
  Stream<NetworkEnvelope> get frames => _inner.frames;

  @override
  bool get isOpen => _inner.isOpen;

  /// The IO transport's close status, forwarded so the decoration stays
  /// transparent to the upstream client's duplicate-dial floor
  /// (`peerCloseCodeOf`) and the close reason reaches the trace.
  @override
  int? get closeCode => peerCloseCodeOf(_inner);

  @override
  String? get closeReason => peerCloseReasonOf(_inner);

  @override
  Future<void> send(NetworkEnvelope envelope) => _inner.send(envelope);

  @override
  Future<void> close() async {
    _closeRequested = true;
    await _inner.close();
    // Also the end for a stream the tap could not observe.
    _ended();
  }

  void _ended({Object? error}) {
    if (_reported) return;
    _reported = true;
    unawaited(_tap?.cancel());
    // Read AFTER the stream completed: dart:io assigns the close status
    // before it closes the socket stream, so this is the peer's frame.
    _onClosed((
      code: peerCloseCodeOf(_inner),
      reason: peerCloseReasonOf(_inner),
      closeRequested: _closeRequested,
      error: error,
      durationMs: DateTime.now().difference(_openedAt).inMilliseconds,
    ));
  }
}
