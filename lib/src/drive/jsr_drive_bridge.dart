import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:typed_data';

import 'drive_provider.dart';

/// The harness-owned JSR drive-provider bridge (gh-2573 v4): extensions
/// deliver remote drive providers through
/// `jsr.ext.drives.registerProvider({id, capabilities, methods})` after the
/// user grants the `drive` capability at trust time. The bridge is
/// DEFENSIVE by contract: every registration is shape-validated, a
/// duplicate provider id resolves last-wins-with-a-warning (unload/reload
/// races never crash the host), every method RESULT is re-validated before
/// it reaches engine/UI code — a buggy or malicious extension surfaces as
/// typed [DriveProviderError]s, never a crash.
///
/// Credentials stay host-side: an extension never sees the session store;
/// the host resolves [ConnectionCredentials] per connection and the bridge
/// hands the provider implementation ONLY the token of the connection it
/// serves (BR4).
final class JsrDriveBridge {
  final Map<String, JsrDriveProviderRegistration> _byProviderId = {};
  final Map<String, String> _extensionOwners = {};

  /// Optional test/observability sink fed the same lines
  /// `developer.log` emits (name `fa.ext.drives`). Null → log-only.
  final void Function(String line)? onLog;

  /// Creates a bridge; [onLog] mirrors every log line to a caller sink.
  JsrDriveBridge({this.onLog});

  /// The registered provider ids (diagnostics/tests).
  List<String> get registeredProviderIds =>
      List.unmodifiable(_byProviderId.keys);

  /// Registers a drive provider delivered by [extensionId]. [descriptor]
  /// must be `{ id, capabilities?, methods? }`; [invoke] performs a single
  /// named method call into the extension. Returns the validated provider
  /// id, or null when the descriptor is malformed (logged, never thrown —
  /// a broken extension must not break boot).
  ///
  /// Duplicate provider id → LAST WINS with a warning (the previous
  /// registration of the same id is replaced and REVOKED — its in-flight
  /// adapters fail typed and its token delivery stops immediately; a live
  /// previous registration from a DIFFERENT extension is replaced too).
  String? registerProvider({
    required String extensionId,
    required Object? descriptor,
    required Future<Object?> Function(String method, Object? args) invoke,
  }) {
    if (extensionId.isEmpty) {
      return _reject(extensionId, 'empty extension id');
    }
    final problems = _validateProviderDescriptor(descriptor);
    if (problems != null) return _reject(extensionId, problems);
    final map = (descriptor! as Map).cast<Object?, Object?>();
    final id = map['id'] as String;
    final capabilities = DriveProviderCapabilities.fromDescriptor(
      map['capabilities'],
    );
    final known = _knownMethods(map['methods']);
    final previous = _byProviderId[id];
    if (previous != null) {
      final message =
          'jsr.ext.drives: duplicate provider id "$id" — last wins '
          '(previous registration from "${previous.extensionId}" replaced)';
      developer.log(message, name: 'fa.ext.drives', level: 800);
      _log(message);
      previous.revoke();
      _extensionOwners.remove(previous.extensionId);
    }
    _byProviderId[id] = JsrDriveProviderRegistration(
      extensionId: extensionId,
      providerId: id,
      capabilities: capabilities,
      methods: Set.unmodifiable(known),
      invoke: invoke,
    );
    _extensionOwners[extensionId] = id;
    return id;
  }

  /// Logs a registration rejection and returns null (the caller's shape).
  String? _reject(String extensionId, String problem) {
    final message =
        'jsr.ext.drives.registerProvider rejected from "$extensionId": '
        '$problem';
    developer.log(message, name: 'fa.ext.drives', level: 900);
    _log(message);
    return null;
  }

  void _log(String message) => onLog?.call(message);

  /// Shape validation of `{id, capabilities?, methods?}`: null when valid,
  /// else the rejection reason.
  String? _validateProviderDescriptor(Object? descriptor) {
    if (descriptor is! Map) return 'descriptor must be a map';
    final map = descriptor.cast<Object?, Object?>();
    final id = map['id'];
    if (id is! String || id.isEmpty || RegExp(r'[\s\x00-\x1f]').hasMatch(id)) {
      return 'id must be a non-empty plain string';
    }
    final known = _knownMethods(map['methods']);
    if (map['methods'] != null && known.isEmpty) {
      return 'methods must be a map/list of method names';
    }
    final methodProblems = _validateKnownMethods(known);
    if (methodProblems != null) return methodProblems;
    final capabilities = DriveProviderCapabilities.fromDescriptor(
      map['capabilities'],
    );
    if (capabilities.supportsChanges && !known.contains('changes')) {
      return 'capabilities.changes requires the "changes" method';
    }
    return null;
  }

  /// Required-method presence + no unknown names; null when clean.
  String? _validateKnownMethods(Set<String> known) {
    for (final method in _requiredMethods) {
      if (!known.contains(method)) {
        return 'missing required method "$method"';
      }
    }
    for (final name in known) {
      if (!_optionalMethods.contains(name) &&
          !_requiredMethods.contains(name)) {
        return 'unknown method "$name"';
      }
    }
    return null;
  }

  static const _requiredMethods = ['list', 'quota'];
  static const _optionalMethods = [
    'changes',
    'meta',
    'versions',
    'rename',
    'delete',
    'download',
    'openUpload',
    'uploadChunk',
    'commitUpload',
    'abortUpload',
    'append',
  ];

  /// The declared method names, from a map (name → handle) or a list.
  static Set<String> _knownMethods(Object? methods) {
    if (methods is Map) return methods.keys.whereType<String>().toSet();
    if (methods is List) return methods.whereType<String>().toSet();
    return <String>{};
  }

  /// Unregisters everything an extension registered (unload). The removed
  /// registration is REVOKED: adapters built from it fail typed from now
  /// on (no further JS invoke, no further token delivery).
  void unregisterExtension(String extensionId) {
    final id = _extensionOwners.remove(extensionId);
    if (id == null) return;
    final registration = _byProviderId[id];
    if (registration != null && registration.extensionId == extensionId) {
      registration.revoke();
      _byProviderId.remove(id);
    }
  }

  /// BR1/BR2: the ONLY provider resolution path. Unknown → null → the
  /// caller disables the feature with a reason; there is no implicit
  /// fallback to any built-in backend.
  JsrDriveProviderRegistration? resolve(String extensionId) {
    final id = _extensionOwners[extensionId];
    return id == null ? null : _byProviderId[id];
  }
}

/// One shape-validated drive provider registration.
final class JsrDriveProviderRegistration {
  JsrDriveProviderRegistration({
    required this.extensionId,
    required this.providerId,
    required this.capabilities,
    required this.methods,
    required this.invoke,
  });

  /// The owning JSR extension's manifest id.
  final String extensionId;

  /// The registration id (unique per bridge; duplicates last-wins).
  final String providerId;
  final DriveProviderCapabilities capabilities;

  /// The method names the extension registered.
  final Set<String> methods;

  /// One method call into the extension: JSON-encodable args in, decoded
  /// JSON (or a Uint8List) out.
  final Future<Object?> Function(String method, Object? args) invoke;

  bool _revoked = false;

  /// Whether this registration was replaced (last-wins) or unloaded; a
  /// revoked registration's adapters fail typed instead of invoking JS
  /// again (E1/E2 — handles released, token delivery stopped).
  bool get isRevoked => _revoked;

  /// Marks this registration dead (bridge-internal; idempotent).
  void revoke() => _revoked = true;
}

/// Adapts a validated [JsrDriveProviderRegistration] to the harness
/// [RemoteDriveProvider] seam. Every result crossing the bridge is
/// re-validated here — malformed payloads become typed
/// [DriveInvalidResponseError]s (BR5), missing methods become typed
/// errors even when a capability flag claimed support.
final class JsrBridgeRemoteDriveProvider implements RemoteDriveProvider {
  JsrBridgeRemoteDriveProvider({
    required this.registration,
    this.credentials = _noCredentials,
  });

  /// The validated registration this adapter wraps.
  final JsrDriveProviderRegistration registration;
  final ConnectionCredentials credentials;

  static Future<String?> _noCredentials() async => null;

  @override
  String get providerId => registration.providerId;

  @override
  DriveProviderCapabilities get capabilities => registration.capabilities;

  /// The extension-visible token for THIS connection only (BR4): the
  /// registration carries the owner id; the host resolves which connection
  /// it belongs to. The bridge itself never touches other connections.
  Future<Object?> _call(String method, Object? args) async {
    final uploadFlow =
        method == 'uploadChunk' ||
        method == 'commitUpload' ||
        method == 'abortUpload';
    final allowed =
        registration.methods.contains(method) ||
        (uploadFlow && registration.methods.contains('openUpload'));
    if (!allowed) {
      throw DriveInvalidResponseError(
        'provider "$providerId" does not implement "$method"',
      );
    }
    if (registration.isRevoked) {
      // Replaced (last-wins) or unloaded (gh-2589 E1/E2): fail typed, the
      // JS side is never invoked again, no token is resolved or delivered.
      throw DriveInvalidResponseError(
        'provider "$providerId" is no longer registered',
      );
    }
    // BR4 per-call token delivery (gh-2589): resolve THIS connection's
    // token for EVERY call — never cached, never stored on the
    // registration, never logged. Null credentials → null token (the
    // provider decides "unauthenticated").
    final token = await connectionToken();
    final invokeArgs = args is Map
        ? (Map<Object?, Object?>.of(args)..['sessionToken'] = token)
        : args;
    Object? result;
    try {
      result = await registration.invoke(method, invokeArgs);
    } on DriveProviderError {
      rethrow;
    } catch (error) {
      // Extension-side crash → typed transient, never a raw escape; the
      // raw message is redacted of token bytes before it can reach a log
      // (E5).
      throw DriveTransientError(
        null,
        'provider "$providerId" failed: ${_redact('$error', token)}',
      );
    }
    if (result is Map && result['error'] is Map) {
      // In-band typed error envelope from the extension; attacker-controlled
      // fields are redacted of token bytes before surfacing (E6).
      final envelope = (result['error'] as Map).cast<Object?, Object?>();
      throw _redactError(_errorFromEnvelope(envelope), token);
    }
    return result;
  }

  /// Replaces [secret] with a redaction marker in [text]; empty/absent
  /// tokens leave the text untouched.
  static String _redact(String text, String? secret) {
    if (secret == null || secret.isEmpty) return text;
    return text.replaceAll(secret, '[redacted:session-token]');
  }

  /// Redacts token bytes out of the attacker-controlled string fields a
  /// typed error carries (conflict revisions, not-found ids, invalid
  /// response messages, transient messages) — E6.
  static DriveProviderError _redactError(
    DriveProviderError error,
    String? token,
  ) => switch (error) {
    DriveConflictError e => DriveConflictError(
      _redact(e.currentRevision, token),
      _redact(e.message, token),
    ),
    DriveNotFoundError e => DriveNotFoundError(
      _redact(e.id, token),
      _redact(e.message, token),
    ),
    DriveInvalidResponseError e => DriveInvalidResponseError(
      _redact(e.message, token),
    ),
    DriveTransientError e => DriveTransientError(
      e.statusCode,
      _redact(e.message, token),
    ),
    _ => error, // quota (ints), graceReadonly, staleCursor, unauthenticated
  };

  DriveProviderError _errorFromEnvelope(Map<Object?, Object?> envelope) {
    final error = _errorFromKnownCode(envelope);
    if (error != null) return error;
    return DriveInvalidResponseError('${envelope['code'] ?? envelope}');
  }

  /// The known in-band error codes → typed errors; null when the code is
  /// unrecognized (the caller falls back to invalid-response).
  DriveProviderError? _errorFromKnownCode(Map<Object?, Object?> envelope) {
    switch (envelope['code']) {
      case 'conflict':
        return DriveConflictError('${envelope['currentRevision'] ?? ''}');
      case 'quotaExceeded':
        return DriveQuotaExceededError(
          _intOr(envelope, 'used'),
          _intOr(envelope, 'limit'),
        );
      case 'graceReadonly':
        return const DriveGraceReadonlyError();
      case 'notFound':
        return DriveNotFoundError('${envelope['id'] ?? ''}');
      case 'unauthenticated':
        return const DriveUnauthenticatedError();
      case 'fileTooLarge':
        return DriveTooLargeError(_intOrNull(envelope, 'maxBytes'));
      case 'staleCursor':
        return const DriveStaleCursorError();
      case 'retryable':
        return DriveTransientError(_intOrNull(envelope, 'status'));
      default:
        return null;
    }
  }

  static int _intOr(Map<Object?, Object?> envelope, String key) =>
      _intOrNull(envelope, key) ?? 0;

  static int? _intOrNull(Map<Object?, Object?> envelope, String key) =>
      envelope[key] is int ? envelope[key] as int : null;

  DriveItemMeta _parseItem(Object? raw, {required String context}) {
    if (raw is! Map) {
      throw DriveInvalidResponseError('$context must be an object');
    }
    final item = raw.cast<Object?, Object?>();
    final id = _requiredString(item, 'id', context);
    final path = _requiredString(item, 'path', context);
    final revision = _requiredString(item, 'revision', context);
    final name = item['name'];
    final size = item['size'];
    final sha256 = item['sha256'];
    final modifiedRaw = item['modifiedAt'];
    return DriveItemMeta(
      id: id,
      path: path,
      name: name is String && name.isNotEmpty ? name : _baseName(path),
      isFolder: item['isFolder'] == true,
      size: size is int ? size : 0,
      revision: revision,
      sha256: sha256 is String && sha256.isNotEmpty ? sha256 : null,
      modifiedAt: modifiedRaw is String ? DateTime.tryParse(modifiedRaw) : null,
    );
  }

  /// A required non-empty string field of a bridge payload; typed invalid
  /// response when absent (BR5 — malformed payloads never escape raw).
  String _requiredString(
    Map<Object?, Object?> map,
    String key,
    String context,
  ) {
    final value = map[key];
    if (value is! String || value.isEmpty) {
      throw DriveInvalidResponseError('$context needs a non-empty "$key"');
    }
    return value;
  }

  @override
  Future<DriveListResult> list(
    String folderPath, {
    bool recursive = false,
    int? limit,
    int offset = 0,
  }) async {
    DrivePaths.validate(folderPath);
    // A caller that names no page size expects the WHOLE listing, and the
    // platform caps a page at 100 items. Returning the first page silently
    // truncated the cloud: past 100 items the second device never saw the
    // sessions stored beyond the cap (owner report — «two devices don't
    // work»). Page through with an offset walk; a short page ends it.
    if (limit == null) {
      const pageSize = 100;
      const maxPages = 200;
      final pages = await listDrivePages(
        (cursor, size) => _listPage(
          folderPath,
          recursive: recursive,
          limit: size,
          offset: cursor,
        ),
        pageSize: pageSize,
        maxPages: maxPages,
      );
      return DriveListResult(items: pages);
    }
    return _listPage(
      folderPath,
      recursive: recursive,
      limit: limit,
      offset: offset,
    );
  }

  Future<DriveListResult> _listPage(
    String folderPath, {
    required bool recursive,
    required int limit,
    required int offset,
  }) async {
    final result = await _call('list', {
      'path': folderPath,
      'recursive': recursive,
      'limit': limit,
      'offset': offset,
    });
    if (result is! Map) {
      throw const DriveInvalidResponseError('list must return an object');
    }
    final map = result.cast<Object?, Object?>();
    final rawItems = map['items'];
    if (rawItems is! List) {
      throw const DriveInvalidResponseError('list.items must be a list');
    }
    return DriveListResult(
      items: rawItems
          .map((item) => _parseItem(item, context: 'list.items'))
          .toList(growable: false),
      hasMore: map['hasMore'] == true,
      total: map['total'] is int ? map['total'] as int : null,
    );
  }

  @override
  Future<DriveChangeBatch> changes(String cursor) async {
    final result = await _call('changes', {'cursor': cursor});
    if (result is! Map) {
      throw const DriveInvalidResponseError('changes must return an object');
    }
    final map = result.cast<Object?, Object?>();
    final rawEntries = map['entries'];
    if (rawEntries is! List) {
      throw const DriveInvalidResponseError('changes.entries must be a list');
    }
    final entries = <DriveChangeEntry>[];
    for (final raw in rawEntries) {
      if (raw is! Map) {
        throw const DriveInvalidResponseError(
          'changes.entries items must be objects',
        );
      }
      final entry = raw.cast<Object?, Object?>();
      final op = entry['op'];
      final isDelete = op == 'delete';
      if (!isDelete && op != 'upsert') {
        throw DriveInvalidResponseError(
          'changes.entries op must be '
          'upsert|delete (got: $op)',
        );
      }
      final header = _parseItem(entry['header'], context: 'changes.header');
      entries.add(
        DriveChangeEntry(
          op: isDelete ? DriveChangeOp.delete : DriveChangeOp.upsert,
          header: header,
        ),
      );
    }
    final nextCursor = map['nextCursor'];
    return DriveChangeBatch(
      entries: entries,
      nextCursor: nextCursor is String && nextCursor.isNotEmpty
          ? nextCursor
          : null,
      hasMore: map['hasMore'] == true,
    );
  }

  @override
  Future<DriveUploadHandle> openUpload(DriveUploadIntent intent) async {
    final result = await _call('openUpload', {
      'path': intent.path,
      'size': intent.size,
      'sha256': intent.sha256,
      'operationId': intent.operationId,
      'baseRevision': ?intent.baseRevision,
    });
    if (result is! Map) {
      throw const DriveInvalidResponseError('openUpload must return an object');
    }
    final uploadId = (result.cast<Object?, Object?>())['uploadId'];
    if (uploadId is! String || uploadId.isEmpty) {
      throw const DriveInvalidResponseError(
        'openUpload needs a non-empty uploadId',
      );
    }
    return _JsrUploadHandle(this, uploadId, intent);
  }

  /// Appends base64-encoded suffix bytes to a file at [baseRevision].
  ///
  /// [operationId] is the outbox operation's stable idempotency key: a
  /// repeated append with the same key must replay the committed revision
  /// instead of appending the suffix again.
  Future<DriveItemMeta> appendContent(
    String id, {
    required int baseRevision,
    required String base64,
    String? operationId,
  }) async {
    final result = await _call('append', {
      'id': id,
      'baseRevision': baseRevision,
      'base64': base64,
      'operationId': ?operationId,
    });
    return _parseItem(result, context: 'append');
  }

  Future<DriveItemMeta> commitUpload(String uploadId) async {
    final result = await _call('commitUpload', {'uploadId': uploadId});
    return _parseItem(result, context: 'commitUpload');
  }

  @override
  Stream<List<int>> download(String id, {String? revision}) async* {
    if (id.isEmpty) throw ArgumentError.value(id, 'id');
    final result = await _call('download', {'id': id, 'revision': ?revision});
    final bytes = _decodeBase64Payload(result, context: 'download');
    if (bytes.isEmpty) return;
    yield bytes;
  }

  Uint8List _decodeBase64Payload(Object? result, {required String context}) {
    String? text;
    if (result is Map) {
      final map = result.cast<Object?, Object?>();
      final value = map['base64'] ?? map['contentBase64'];
      if (value is String) text = value;
    } else if (result is String) {
      text = result;
    }
    if (text == null) {
      throw DriveInvalidResponseError('$context must return base64 content');
    }
    try {
      final normalized = text.replaceAll('\n', '').replaceAll('\r', '');
      return base64Decode(normalized);
    } on FormatException {
      throw DriveInvalidResponseError('$context base64 payload is malformed');
    }
  }

  @override
  Future<DriveItemMeta> meta(String id) async {
    if (id.isEmpty) throw ArgumentError.value(id, 'id');
    return _parseItem(await _call('meta', {'id': id}), context: 'meta');
  }

  @override
  Future<List<DriveItemVersion>> versions(String id) async {
    if (id.isEmpty) throw ArgumentError.value(id, 'id');
    return _parseVersions(await _call('versions', {'id': id}));
  }

  List<DriveItemVersion> _parseVersions(Object? result) {
    if (result is! Map) {
      throw const DriveInvalidResponseError('versions must return an object');
    }
    final raw = (result.cast<Object?, Object?>())['versions'];
    if (raw is! List) {
      throw const DriveInvalidResponseError('versions must be a list');
    }
    return [for (final entry in raw) _parseVersion(entry)];
  }

  DriveItemVersion _parseVersion(Object? entry) {
    if (entry is! Map) {
      throw const DriveInvalidResponseError('versions entries must be objects');
    }
    final version = entry.cast<Object?, Object?>();
    return DriveItemVersion(
      revision: _requiredRevision(version),
      size: version['size'] is int ? version['size'] as int : 0,
      modifiedAt: _parseModifiedAt(version['modifiedAt']),
      sha256: version['sha256'] is String ? version['sha256'] as String : null,
      label: version['label'] is String ? version['label'] as String : null,
    );
  }

  String _requiredRevision(Map<Object?, Object?> version) {
    final revision = version['revision'];
    if (revision is! String || revision.isEmpty) {
      throw const DriveInvalidResponseError('versions needs a revision');
    }
    return revision;
  }

  DateTime _parseModifiedAt(Object? raw) => raw is String
      ? DateTime.tryParse(raw) ?? DateTime.fromMillisecondsSinceEpoch(0)
      : DateTime.fromMillisecondsSinceEpoch(0);

  @override
  Future<DriveItemMeta> rename(
    String id,
    String newPath, {
    String? ifMatch,
  }) async {
    if (id.isEmpty) throw ArgumentError.value(id, 'id');
    DrivePaths.validate(newPath);
    return _parseItem(
      await _call('rename', {
        'id': id,
        'newPath': newPath,
        'ifMatch': ?ifMatch,
      }),
      context: 'rename',
    );
  }

  @override
  Future<void> delete(String id, {String? baseRevision}) async {
    if (id.isEmpty) throw ArgumentError.value(id, 'id');
    await _call('delete', {'id': id, 'baseRevision': ?baseRevision});
  }

  @override
  Future<DriveQuota> quota() async {
    final result = await _call('quota', {});
    if (result is! Map) {
      throw const DriveInvalidResponseError('quota must return an object');
    }
    final map = result.cast<Object?, Object?>();
    final used = map['used'];
    final limit = map['limit'];
    if (used is! int || limit is! int) {
      throw const DriveInvalidResponseError('quota needs used/limit ints');
    }
    return DriveQuota(used: used, limit: limit);
  }

  /// The connection-scoped token the bridge resolves for the owning
  /// extension (BR4). Never the session store itself.
  Future<String?> connectionToken() => credentials();
}

/// One open upload session into a JSR provider: the body crosses as
/// base64-encoded chunk calls, then `commitUpload` returns the committed
/// item header (server-verified sha256 per the extension's contract).
final class _JsrUploadHandle implements DriveUploadHandle {
  _JsrUploadHandle(this._provider, this.uploadId, this.intent);

  final JsrBridgeRemoteDriveProvider _provider;
  final String uploadId;
  final DriveUploadIntent intent;
  bool _aborted = false;

  @override
  Future<DriveItemMeta> upload(Stream<List<int>> body) async {
    if (_aborted) throw StateError('upload already aborted');
    final builder = BytesBuilder();
    await for (final chunk in body) {
      builder.add(chunk);
    }
    await _provider._call('uploadChunk', {
      'uploadId': uploadId,
      'base64': base64Encode(builder.takeBytes()),
    });
    return _provider.commitUpload(uploadId);
  }

  @override
  Future<void> abort() async {
    _aborted = true;
    try {
      await _provider._call('abortUpload', {'uploadId': uploadId});
    } on DriveProviderError {
      // Best-effort discard — offline aborts stay silent.
    }
  }
}

String _baseName(String path) {
  final slash = path.lastIndexOf('/');
  return slash < 0 ? path : path.substring(slash + 1);
}

/// The reference drive provider (gh-2573 v4): an in-memory, zero-network
/// JSR extension registered through the SAME [JsrDriveBridge] validation
/// every extension passes — the shape host connectors copy. It hardcodes
/// NO product API: paths, headers and quota live in memory.
final class ExampleDriveExtension {
  ExampleDriveExtension({this.extensionId = 'example-drive'});

  final String extensionId;

  final Map<String, DriveItemMeta> _tree = {};
  final Map<String, Uint8List> _bodies = {};
  final Map<String, Map<String, Object?>> _uploadSessions = {};
  final List<String> _uploadOrder = [];
  int _revisionCounter = 0;

  /// Registers into [bridge]; returns the provider id.
  String register(JsrDriveBridge bridge) => bridge.registerProvider(
    extensionId: extensionId,
    descriptor: {
      'id': extensionId,
      'capabilities': {'changes': true, 'versions': false, 'rename': false},
      'methods': ['list', 'changes', 'meta', 'quota', 'download', 'openUpload'],
    },
    invoke: _invoke,
  )!;

  Future<Object?> _invoke(String method, Object? args) async {
    final map = args is Map ? args.cast<Object?, Object?>() : const {};
    final readAnswer = _readInvoke(method, map);
    if (readAnswer != null) return readAnswer;
    final writeAnswer = _writeInvoke(method, map);
    if (writeAnswer != null) return writeAnswer;
    return {
      'error': {'code': 'invalidMethod'},
    };
  }

  /// The read plane: list / changes / meta / download / quota. Null when
  /// [method] is not a read method.
  Map<String, Object?>? _readInvoke(String method, Map<Object?, Object?> map) {
    switch (method) {
      case 'list':
        return _listInvoke(map);
      case 'changes':
        return _changesInvoke(map);
      case 'meta':
        return _metaInvoke(map);
      case 'download':
        return _downloadInvoke(map);
      case 'quota':
        return {'used': _bodies.length * 1024, 'limit': 10 * 1024 * 1024};
      default:
        return null;
    }
  }

  /// The write plane: the upload session flow + delete. Null when
  /// [method] is not a write method.
  Map<String, Object?>? _writeInvoke(String method, Map<Object?, Object?> map) {
    switch (method) {
      case 'openUpload':
      case 'uploadChunk':
      case 'commitUpload':
      case 'abortUpload':
        return _uploadInvoke(method, map);
      case 'delete':
        return _deleteInvoke(map);
      default:
        return null;
    }
  }

  Map<String, Object?> _metaInvoke(Map<Object?, Object?> map) {
    final id = map['id'];
    final item = _tree[id];
    if (item == null) {
      return {
        'error': {'code': 'notFound', 'id': id},
      };
    }
    return _itemJson(item);
  }

  Map<String, Object?> _downloadInvoke(Map<Object?, Object?> map) {
    final id = map['id'];
    final item = _tree[id];
    if (item == null) {
      return {
        'error': {'code': 'notFound', 'id': id},
      };
    }
    final body = _bodies[item.id];
    return {'base64': body == null ? '' : base64Encode(body)};
  }

  Map<String, Object?> _listInvoke(Map<Object?, Object?> map) {
    final path = map['path'] is String ? map['path'] as String : '/';
    final offset = map['offset'] is int ? map['offset'] as int : 0;
    final limitRaw = map['limit'];
    final limit = limitRaw is int && limitRaw > 0 ? limitRaw : 100;
    final prefix = path == '/' ? '/' : '$path/';
    final matches =
        _tree.values
            .where((item) => item.path != path && item.path.startsWith(prefix))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    final page = matches.skip(offset).take(limit).toList(growable: false);
    return {
      'items': [for (final item in page) _itemJson(item)],
      'hasMore': offset + page.length < matches.length,
      'total': matches.length,
    };
  }

  Map<String, Object?> _changesInvoke(Map<Object?, Object?> map) {
    // The reference keeps ONE cursor generation (revision-counter stamps);
    // any other non-empty cursor is stale by definition — the engine
    // answers a stale signal with a full re-list.
    final stamp = 'rev-$_revisionCounter';
    final cursorRaw = map['cursor'];
    final cursor = cursorRaw is String ? cursorRaw : '';
    if (cursor.isNotEmpty && cursor != stamp) {
      return {
        'error': {'code': 'staleCursor'},
      };
    }
    return {
      'entries': [
        for (final item in _tree.values)
          {'op': 'upsert', 'header': _itemJson(item)},
      ],
      'nextCursor': stamp,
      'hasMore': false,
    };
  }

  Map<String, Object?> _uploadInvoke(String method, Map<Object?, Object?> map) {
    switch (method) {
      case 'openUpload':
        final uploadId = 'up-${_uploadOrder.length + 1}';
        _uploadSessions[uploadId] = {
          'path': map['path'] is String ? map['path'] as String : '/file.bin',
        };
        _uploadOrder.add(uploadId);
        return {'uploadId': uploadId};
      case 'uploadChunk':
        final session = _uploadSessions[map['uploadId']];
        if (session == null) {
          return {
            'error': {'code': 'retryable', 'status': 400},
          };
        }
        session['chunk'] = base64Decode(map['base64'] as String? ?? '');
        return {'ok': true};
      case 'commitUpload':
        return _commitInvoke(map['uploadId']);
      default: // abortUpload
        _uploadSessions.remove(map['uploadId']);
        return {'ok': true};
    }
  }

  Map<String, Object?> _commitInvoke(Object? uploadId) {
    final session = _uploadSessions.remove(uploadId);
    if (session == null) {
      return {
        'error': {'code': 'retryable', 'status': 400},
      };
    }
    final chunk = session['chunk'];
    final path = session['path'];
    return _itemJson(
      _commitBytes(
        chunk is Uint8List ? chunk : Uint8List(0),
        path is String ? path : '/file.bin',
      ),
    );
  }

  Map<String, Object?> _deleteInvoke(Map<Object?, Object?> map) {
    final id = map['id'];
    final item = _tree.remove(id);
    if (item == null) {
      return {
        'error': {'code': 'notFound', 'id': id},
      };
    }
    _bodies.remove(id);
    _revisionCounter += 1;
    return {'ok': true};
  }

  DriveItemMeta _commitBytes(Uint8List bytes, String path) {
    _revisionCounter += 1;
    final id = 'example-$_revisionCounter';
    final now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    final header = DriveItemMeta(
      id: id,
      path: path,
      name: _baseName(path),
      isFolder: false,
      size: bytes.length,
      revision: 'rev-$_revisionCounter',
      sha256: null,
      modifiedAt: now,
    );
    _tree[id] = header;
    _bodies[id] = bytes;
    return header;
  }

  /// Seeds a file at an exact path (test scaffolding — NOT a provider
  /// method; the reference provider's tree starts empty).
  void seed(String path, String text) {
    _revisionCounter += 1;
    final id = 'seed-$_revisionCounter';
    final header = DriveItemMeta(
      id: id,
      path: path,
      name: _baseName(path),
      isFolder: false,
      size: utf8.encode(text).length,
      revision: 'rev-$_revisionCounter',
      modifiedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
    );
    _tree[id] = header;
    _bodies[id] = Uint8List.fromList(utf8.encode(text));
  }

  Map<String, Object?> _itemJson(DriveItemMeta item) => {
    'id': item.id,
    'path': item.path,
    'name': item.name,
    'isFolder': item.isFolder,
    'size': item.size,
    'revision': item.revision,
    'sha256': ?item.sha256,
    'modifiedAt': item.modifiedAt?.toIso8601String(),
  };
}
