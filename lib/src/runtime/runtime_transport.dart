/// Transport seam between the host and the shared background runtime.
///
/// One implementation per platform family, all carrying the same
/// [RuntimeMessage] maps:
///  * [InlineRuntimeTransport] — same isolate (tests, fallback);
///  * native `Isolate.spawn` transport (Android, iOS, macOS, Windows, Linux);
///  * web `Worker` transport (Dart compiled with `dart compile js`).
library;

import 'dart:async';

import 'runtime_protocol.dart';

/// Host side of a runtime connection.
abstract interface class RuntimeTransport {
  /// Sends one request and completes with its response.
  Future<RuntimeResponse> send(RuntimeRequest request);

  /// Unsolicited runtime events (snapshot changes, status).
  Stream<RuntimeEvent> get events;

  /// Serves a host call issued by the runtime (provider, token, files...).
  set hostHandler(
    Future<RuntimeHostResult> Function(RuntimeHostCall call)? handler,
  );

  /// Completes if the runtime stops unexpectedly.
  Future<void> get done;

  Future<void> close();
}

/// Runtime side endpoint used by transports to deliver host messages into
/// the shared runtime and to emit runtime messages back to the host.
abstract interface class RuntimeEndpoint {
  Future<void> onHostMessage(RuntimeMessage message);
}
