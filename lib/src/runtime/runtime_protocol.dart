/// Message protocol shared by the background Dart runtime and its host.
///
/// Phase 2 (Drive sync in a background isolate / Web Worker) and Phase 3
/// (agents and tools in the same runtime) exchange these messages over a
/// thin platform transport: `Isolate.spawn` ports on Android, iOS, macOS,
/// Windows and Linux, and `postMessage` on a Dart-compiled Web Worker.
/// This library is pure Dart: no Flutter, `dart:io` or JS interop imports,
/// so the same code compiles for every target.
///
/// Every message has a map form ([RuntimeMessage.toMap]) built only from
/// structured-cloneable values (strings, numbers, booleans, null, lists,
/// string-keyed maps and [Uint8List]), so the web transport can post it
/// without JSON/base64 round-trips and the native transport can send it
/// as-is.
library;

import 'dart:typed_data';

/// Protocol revision. A runtime and host with different revisions refuse to
/// talk instead of misinterpreting messages.
const int runtimeProtocolVersion = 1;

/// Kind of runtime message.
enum RuntimeMessageKind {
  /// Host → runtime: invoke [RuntimeRequest.method].
  request,

  /// Runtime → host: result of a request.
  response,

  /// Runtime → host: unsolicited state change (snapshot saved, progress).
  event,

  /// Runtime → host: call a host service (provider, token, files, UI).
  hostCall,

  /// Host → runtime: result of a host call.
  hostResult,
}

RuntimeMessageKind _kindFromName(Object? name) =>
    RuntimeMessageKind.values.firstWhere(
      (kind) => kind.name == name,
      orElse: () =>
          throw FormatException('unknown runtime message kind: $name'),
    );

/// Base type of every protocol message.
sealed class RuntimeMessage {
  const RuntimeMessage({required this.id});

  /// Correlation id. Responses echo the request id; host results echo the
  /// host call id. Events use 0.
  final int id;

  RuntimeMessageKind get kind;

  Map<String, Object?> toMap();

  /// Decodes any protocol message from its map form.
  static RuntimeMessage fromMap(Map<String, Object?> map) {
    final version = map['v'];
    if (version != runtimeProtocolVersion) {
      throw FormatException('unsupported runtime protocol version: $version');
    }
    return switch (_kindFromName(map['kind'])) {
      RuntimeMessageKind.request => RuntimeRequest.fromMap(map),
      RuntimeMessageKind.response => RuntimeResponse.fromMap(map),
      RuntimeMessageKind.event => RuntimeEvent.fromMap(map),
      RuntimeMessageKind.hostCall => RuntimeHostCall.fromMap(map),
      RuntimeMessageKind.hostResult => RuntimeHostResult.fromMap(map),
    };
  }
}

Map<String, Object?> _envelope(RuntimeMessageKind kind, int id) => {
  'v': runtimeProtocolVersion,
  'kind': kind.name,
  'id': id,
};

int _id(Map<String, Object?> map) {
  final id = map['id'];
  if (id is! int) throw FormatException('runtime message id must be an int');
  return id;
}

Map<String, Object?> _payload(Map<String, Object?> map) {
  final payload = map['payload'];
  if (payload == null) return const {};
  if (payload is Map) return payload.cast<String, Object?>();
  throw const FormatException('runtime message payload must be a map');
}

String _string(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is! String) throw FormatException('runtime message $key missing');
  return value;
}

/// Host → runtime request. Drive methods (Phase 2): `drive.enqueueUpload`,
/// `drive.enqueueDelete`, `drive.flush`, `drive.pull`, `drive.hydrate`,
/// `drive.snapshot`. Agent methods (Phase 3): `agent.prompt`,
/// `agent.steer`, `agent.cancel`, `fs.read`, `fs.list`, ...
final class RuntimeRequest extends RuntimeMessage {
  const RuntimeRequest({
    required super.id,
    required this.method,
    this.params = const {},
  });

  final String method;
  final Map<String, Object?> params;

  factory RuntimeRequest.fromMap(Map<String, Object?> map) => RuntimeRequest(
    id: _id(map),
    method: _string(map, 'method'),
    params: _payload(map),
  );

  @override
  RuntimeMessageKind get kind => RuntimeMessageKind.request;

  @override
  Map<String, Object?> toMap() => {
    ..._envelope(kind, id),
    'method': method,
    'payload': params,
  };
}

/// Typed failure carried by a response or host result.
final class RuntimeError {
  const RuntimeError({required this.code, required this.message, this.details});

  /// Stable machine-readable code, e.g. a [DriveErrorKind] name or
  /// `unsupported`, `protocol`, `workerCrashed`.
  final String code;
  final String message;
  final Map<String, Object?>? details;

  Map<String, Object?> toMap() => {
    'code': code,
    'message': message,
    if (details != null) 'details': details,
  };

  factory RuntimeError.fromMap(Map<String, Object?> map) => RuntimeError(
    code: _string(map, 'code'),
    message: map['message'] is String ? map['message']! as String : '',
    details: map['details'] is Map
        ? (map['details']! as Map).cast<String, Object?>()
        : null,
  );
}

RuntimeError? _error(Map<String, Object?> map) {
  final error = map['error'];
  if (error == null) return null;
  if (error is Map) return RuntimeError.fromMap(error.cast<String, Object?>());
  throw const FormatException('runtime error must be a map');
}

/// Runtime → host response.
final class RuntimeResponse extends RuntimeMessage {
  const RuntimeResponse.ok({required super.id, this.result = const {}})
    : error = null;

  const RuntimeResponse.failure({
    required super.id,
    required RuntimeError this.error,
  }) : result = const {};

  final Map<String, Object?> result;
  final RuntimeError? error;

  bool get isOk => error == null;

  factory RuntimeResponse.fromMap(Map<String, Object?> map) {
    final error = _error(map);
    final id = _id(map);
    if (error != null) return RuntimeResponse.failure(id: id, error: error);
    return RuntimeResponse.ok(id: id, result: _payload(map));
  }

  @override
  RuntimeMessageKind get kind => RuntimeMessageKind.response;

  @override
  Map<String, Object?> toMap() => {
    ..._envelope(kind, id),
    if (error == null) 'payload': result else 'error': error!.toMap(),
  };
}

/// Runtime → host event.
final class RuntimeEvent extends RuntimeMessage {
  const RuntimeEvent({required this.topic, this.data = const {}})
    : super(id: 0);

  /// E.g. `drive.snapshotChanged`, `drive.status`, `agent.delta`,
  /// `agent.toolStatus`, `view.projection`.
  final String topic;
  final Map<String, Object?> data;

  factory RuntimeEvent.fromMap(Map<String, Object?> map) =>
      RuntimeEvent(topic: _string(map, 'topic'), data: _payload(map));

  @override
  RuntimeMessageKind get kind => RuntimeMessageKind.event;

  @override
  Map<String, Object?> toMap() => {
    ..._envelope(kind, id),
    'topic': topic,
    'payload': data,
  };
}

/// Host services the runtime calls back into. These stay on the main side
/// because they depend on the JS extension runtime, the account session,
/// Flutter plugins or UI prompts.
enum RuntimeHostService {
  /// Drive provider calls through the registered JS extension bridge.
  driveProvider,

  /// Current account token (`ensureFreshJwt`), resolved per call.
  token,

  /// Sandbox file access while the main side still owns the files
  /// (web, Phase 2).
  fileEnv,

  /// Approval and ask prompts answered by the UI.
  interaction,

  /// Plugin-backed tools (calendar, contacts, health, notify, ...).
  pluginTool,
}

RuntimeHostService _serviceFromName(Object? name) =>
    RuntimeHostService.values.firstWhere(
      (service) => service.name == name,
      orElse: () => throw FormatException('unknown host service: $name'),
    );

/// Runtime → host call.
final class RuntimeHostCall extends RuntimeMessage {
  const RuntimeHostCall({
    required super.id,
    required this.service,
    required this.method,
    this.args = const {},
  });

  final RuntimeHostService service;
  final String method;
  final Map<String, Object?> args;

  factory RuntimeHostCall.fromMap(Map<String, Object?> map) => RuntimeHostCall(
    id: _id(map),
    service: _serviceFromName(map['service']),
    method: _string(map, 'method'),
    args: _payload(map),
  );

  @override
  RuntimeMessageKind get kind => RuntimeMessageKind.hostCall;

  @override
  Map<String, Object?> toMap() => {
    ..._envelope(kind, id),
    'service': service.name,
    'method': method,
    'payload': args,
  };
}

/// Host → runtime result of a [RuntimeHostCall].
final class RuntimeHostResult extends RuntimeMessage {
  const RuntimeHostResult.ok({required super.id, this.result = const {}})
    : error = null;

  const RuntimeHostResult.failure({
    required super.id,
    required RuntimeError this.error,
  }) : result = const {};

  final Map<String, Object?> result;
  final RuntimeError? error;

  bool get isOk => error == null;

  factory RuntimeHostResult.fromMap(Map<String, Object?> map) {
    final error = _error(map);
    final id = _id(map);
    if (error != null) return RuntimeHostResult.failure(id: id, error: error);
    return RuntimeHostResult.ok(id: id, result: _payload(map));
  }

  @override
  RuntimeMessageKind get kind => RuntimeMessageKind.hostResult;

  @override
  Map<String, Object?> toMap() => {
    ..._envelope(kind, id),
    if (error == null) 'payload': result else 'error': error!.toMap(),
  };
}

/// Host-side implementation of the services a runtime calls.
///
/// One interface per boundary keeps the runtime independent of Flutter,
/// plugins and the JS extension host. Implementations translate to the
/// existing Dart objects (`DriveSyncProvider`, `NetworkSessionManager`,
/// `ExecutionEnv`, approval handlers, plugin tools).
abstract interface class RuntimeHostServices {
  Future<RuntimeHostResult> handleHostCall(RuntimeHostCall call);
}

/// Drive provider RPC: mirrors `DriveSyncProvider` methods by name
/// (`list`, `get`, `download`, `upload`, `delete`, `changes`, `append`).
abstract interface class RuntimeDriveProviderHost {
  Future<Map<String, Object?>> callProvider(
    String method,
    Map<String, Object?> args,
  );
}

/// Token RPC: returns the current bearer token, or null when signed out.
abstract interface class RuntimeTokenHost {
  Future<String?> currentToken();
}

/// Sandbox file RPC used while the host owns the live files.
abstract interface class RuntimeFileEnvHost {
  Future<Uint8List?> readFile(String path);
  Future<void> writeFile(String path, Uint8List bytes);
  Future<void> removeFile(String path);
  Future<bool> exists(String path);
}

/// Approval / ask RPC answered by the UI.
abstract interface class RuntimeInteractionHost {
  Future<Map<String, Object?>> ask(String kind, Map<String, Object?> request);
}

/// Plugin tool RPC (calendar, contacts, health, notify, ...).
abstract interface class RuntimePluginToolHost {
  Future<Map<String, Object?>> executeTool(
    String tool,
    Map<String, Object?> args,
  );
}
