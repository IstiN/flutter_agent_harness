/// Starts the shared background agent runtime for the Flutter app.
///
/// Web: the compiled Dart Web Worker (`fah_drive_worker.js`) that also owns
/// the sandbox, MemoryShell and Drive sync when started unified.
/// Native (Android, iOS, Windows, macOS, Linux): an `Isolate.spawn` worker.
/// Returns null when the worker cannot start so callers fall back to the
/// inline agent on the UI isolate.
library;

export 'agent_background_runtime_stub.dart'
    if (dart.library.io) 'agent_background_runtime_io.dart'
    if (dart.library.js_interop) 'agent_background_runtime_web.dart';
