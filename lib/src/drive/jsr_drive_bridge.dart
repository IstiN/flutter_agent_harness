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
  /// registration of the same id is replaced; a live previous registration
  /// from a DIFFERENT extension is also replaced and warned).
  String? registerProvider({
    required String extensionId,
    required Object? descriptor,
    required Future<Object?> Function(String method, Object? args) invoke,
  }) {
    String? warn(String problem) {
      developer.log(
        'jsr.ext.drives.registerProvider rejected from "$extensionId": '
        '$problem',
        name: 'fa.ext.drives',
        level: 900,
      );
      return null;
    }

    if (extensionId.isEmpty) return warn('empty extension id');
    if (descriptor is! Map) return warn('descriptor must be a map');
    final map = descriptor.cast<Object?, Object?>();
    final id = map['id'];
    if (id is! String || id.isEmpty || RegExp(r'[\s\x00-\x1f]').hasMatch(id)) {
      return warn('id must be a non-empty plain string');
    }
    final capabilities = DriveProviderCapabilities.fromDescriptor(
      map['capabilities'],
    );
    final methods = map['methods'];
    if (methods != null && methods is! Map) {
      return warn('methods must be a map of method names');
    }
    final known = methods is Map
        ? methods.keys
              .whereType<String>()
              .toSet()
        : <String>{};
    const requiredMethods = ['list', 'quota'];
    for (final method in requiredMethods) {
      if (!known.contains(method)) {
        return warn('missing required method "$method"');
      }
    }
    const optionalMethods = [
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
    ];
    for (final name in known) {
      if (!optionalMethods.contains(name) && !requiredMethods.contains(name)) {
        return warn('unknown method "$name"');
      }
    }
    if (capabilities.supportsChanges && !known.contains('changes')) {
      return warn('capabilities.changes requires the "changes" method');
    }
    final previous = _byProviderId[id];
    if (previous != null) {
      developer.log(
        'jsr.ext.drives: duplicate provider id "$id" — last wins '
        '(previous registration from "${previous.extensionId}" replaced)',
        name: 'fa.ext.drives',
        level: 800,
      );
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

  /// Unregisters everything an extension registered (unload).
  void unregisterExtension(String extensionId) {
    final id = _extensionOwners.remove(extensionId);
    if (id == null) return;
    final registration = _byProviderId[id];
    if (registration != null && registration.extensionId == extensionId) {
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
  const JsrDriveProviderRegistration({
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
}

/// Adapts a validated [JsrDriveProviderRegistration] to the harness
/// [RemoteDriveProvider] seam. Every result crossing the bridge is
/// re-validated here — malformed payloads become typed
/// [DriveInvalidResponseError]s (BR5), missing methods become typed
/// errors even when a capability flag claimed support.
final class JsrBridgeRemoteDriveProvider implements RemoteDriveProvider {
  JsrBridgeRemoteDriveProvider({
    required JsrDriveProviderRegistration registration,
    ConnectionCredentials credentials = _noCredentials,
  }) : _registration = registration,
       _credentials = credentials;

  final JsrDriveProviderRegistration _registration;
  final ConnectionCredentials _credentials;

  static Future<String?> _noCredentials() async => null;

  @override
  String get providerId => _registration.providerId;

  @override
  DriveProviderCapabilities get capabilities => _registration.capabilities;

  /// The extension-visible token for THIS connection only (BR4): the
  /// registration carries the owner id; the host resolves which connection
  /// it belongs to. The bridge itself never touches other connections.
  Future<Object?> _call(String method, Object? args) async {
    final uploadFlow = method == 'uploadChunk' || method == 'commitUpload' ||
        method == 'abortUpload';
    final allowed = _registration.methods.contains(method) ||
        (uploadFlow && _registration.methods.contains('openUpload'));
    if (!allowed) {
      throw DriveInvalidResponseError(
        'provider "$providerId" does not implement "$method"',
      );
    }
    Object? result;
    try {
      result = await _registration.invoke(method, args);
    } on DriveProviderError {
      rethrow;
    } catch (error) {
      // Extension-side crash → typed transient, never a raw escape.
      throw DriveTransientError(null, 'provider "$providerId" failed: $error');
    }
    if (result is Map && result['error'] is Map) {
      // In-band typed error envelope from the extension.
      final envelope = (result['error'] as Map).cast<Object?, Object?>();
      throw _errorFromEnvelope(envelope);
    }
    return result;
  }

  DriveProviderError _errorFromEnvelope(Map<Object?, Object?> envelope) {
    switch (envelope['code']) {
      case 'conflict':
        return DriveConflictError('${envelope['currentRevision'] ?? ''}');
      case 'quotaExceeded':
        return DriveQuotaExceededError(
          envelope['used'] is int ? envelope['used'] as int : 0,
          envelope['limit'] is int ? envelope['limit'] as int : 0,
        );
      case 'graceReadonly':
        return const DriveGraceReadonlyError();
      case 'notFound':
        return DriveNotFoundError('${envelope['id'] ?? ''}');
      case 'unauthenticated':
        return const DriveUnauthenticatedError();
      case 'fileTooLarge':
        return DriveTooLargeError(
          envelope['maxBytes'] is int ? envelope['maxBytes'] as int : null,
        );
      case 'staleCursor':
        return const DriveStaleCursorError();
      case 'retryable':
        return DriveTransientError(
          envelope['status'] is int ? envelope['status'] as int : null,
        );
      default:
        return DriveInvalidResponseError('${envelope['code'] ?? envelope}');
    }
  }

  DriveItemMeta _parseItem(Object? raw, {required String context}) {
    if (raw is! Map) {
      throw DriveInvalidResponseError('$context must be an object');
    }
    final item = raw.cast<Object?, Object?>();
    final id = item['id'];
    final path = item['path'];
    final revision = item['revision'];
    if (id is! String || id.isEmpty) {
      throw DriveInvalidResponseError('$context needs a non-empty id');
    }
    if (path is! String || path.isEmpty) {
      throw DriveInvalidResponseError('$context needs a non-empty path');
    }
    if (revision is! String || revision.isEmpty) {
      throw DriveInvalidResponseError('$context needs a revision');
    }
    final name = item['name'];
    final size = item['size'];
    final isFolder = item['isFolder'];
    final sha256 = item['sha256'];
    final modifiedRaw = item['modifiedAt'];
    return DriveItemMeta(
      id: id,
      path: path,
      name: name is String && name.isNotEmpty ? name : _baseName(path),
      isFolder: isFolder == true,
      size: size is int ? size : 0,
      revision: revision,
      sha256: sha256 is String && sha256.isNotEmpty ? sha256 : null,
      modifiedAt: modifiedRaw is String ? DateTime.tryParse(modifiedRaw) : null,
    );
  }

  @override
  Future<DriveListResult> list(
    String folderPath, {
    bool recursive = false,
    int? limit,
    int offset = 0,
  }) async {
    DrivePaths.validate(folderPath);
    final result = await _call('list', {
      'path': folderPath,
      'recursive': recursive,
      'limit': ?limit,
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
        throw DriveInvalidResponseError('changes.entries op must be '
            'upsert|delete (got: $op)');
      }
      final header = _parseItem(entry['header'], context: 'changes.header');
      entries.add(DriveChangeEntry(op: isDelete ? DriveChangeOp.delete : DriveChangeOp.upsert, header: header));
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
    final uploadId = result is Map
        ? (result.cast<Object?, Object?>())['uploadId']
        : null;
    if (uploadId is! String || uploadId.isEmpty) {
      throw const DriveInvalidResponseError(
        'openUpload needs a non-empty uploadId',
      );
    }
    return _JsrUploadHandle(this, uploadId, intent);
  }

  Future<DriveItemMeta> commitUpload(String uploadId) async {
    final result = await _call('commitUpload', {'uploadId': uploadId});
    return _parseItem(result, context: 'commitUpload');
  }

  @override
  Stream<List<int>> download(String id, {String? revision}) async* {
    if (id.isEmpty) throw ArgumentError.value(id, 'id');
    final result = await _call('download', {'id': id, 'revision': ?revision});
    final bytes = _decodeBase64Payload(
      result,
      context: 'download',
    );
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
    final result = await _call('versions', {'id': id});
    if (result is! Map) {
      throw const DriveInvalidResponseError('versions must return an object');
    }
    final raw = result is Map
        ? (result.cast<Object?, Object?>())['versions']
        : null;
    if (raw is! List) {
      throw const DriveInvalidResponseError('versions must be a list');
    }
    return raw.map((entry) {
      if (entry is! Map) {
        throw const DriveInvalidResponseError(
          'versions entries must be objects',
        );
      }
      final version = entry.cast<Object?, Object?>();
      final revision = version['revision'];
      if (revision is! String || revision.isEmpty) {
        throw const DriveInvalidResponseError('versions needs a revision');
      }
      final modifiedRaw = version['modifiedAt'];
      return DriveItemVersion(
        revision: revision,
        size: version['size'] is int ? version['size'] as int : 0,
        modifiedAt: modifiedRaw is String
            ? DateTime.tryParse(modifiedRaw) ??
                  DateTime.fromMillisecondsSinceEpoch(0)
            : DateTime.fromMillisecondsSinceEpoch(0),
        sha256: version['sha256'] is String
            ? version['sha256'] as String
            : null,
        label: version['label'] is String ? version['label'] as String : null,
      );
    }).toList(growable: false);
  }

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
  Future<String?> connectionToken() => _credentials();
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
  final Map<String, Map<String, Uint8List>> _uploadSessions = {};
  final List<String> _uploadOrder = [];
  int _revisionCounter = 0;
  String? _cursor;

  /// Registers into [bridge]; returns the provider id.
  String register(JsrDriveBridge bridge) => bridge.registerProvider(
        extensionId: extensionId,
        descriptor: {
          'id': extensionId,
          'capabilities': {
            'changes': true,
            'versions': false,
            'rename': false,
          },
          'methods': [
            'list',
            'changes',
            'meta',
            'quota',
            'download',
            'openUpload',
          ],
        },
        invoke: _invoke,
      )!;

  Future<Object?> _invoke(String method, Object? args) async {
    final map = args is Map ? args.cast<Object?, Object?>() : const {};
    switch (method) {
      case 'list':
        final path = map['path'] is String ? map['path'] as String : '/';
        final offset = map['offset'] is int ? map['offset'] as int : 0;
        final limitRaw = map['limit'];
        final limit = limitRaw is int && limitRaw > 0 ? limitRaw : 100;
        final prefix = path == '/' ? '/' : '$path/';
        final matches = _tree.values
            .where((item) => item.path != path && item.path.startsWith(prefix))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
        final page = matches.skip(offset).take(limit).toList(growable: false);
        return {
          'items': [
            for (final item in page) _itemJson(item),
          ],
          'hasMore': offset + page.length < matches.length,
          'total': matches.length,
        };
      case 'changes':
        final cursorRaw = map['cursor'];
        // The reference keeps ONE cursor generation (revision-counter
        // stamps); any other non-empty cursor is stale by definition —
        // the engine answers a stale signal with a full re-list.
        final stamp = 'rev-$_revisionCounter';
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
      case 'meta':
        final item = _tree[map['id']];
        if (item == null) {
          return {
            'error': {'code': 'notFound', 'id': map['id']},
          };
        }
        return _itemJson(item);
      case 'quota':
        return {'used': _bodies.length * 1024, 'limit': 10 * 1024 * 1024};
      case 'download':
        final item = _tree[map['id']];
        if (item == null) {
          return {
            'error': {'code': 'notFound', 'id': map['id']},
          };
        }
        final body = _bodies[item.id];
        return {'base64': body == null ? '' : base64Encode(body)};
      case 'openUpload':
        final uploadId = 'up-${_uploadOrder.length + 1}';
        _uploadSessions[uploadId] = {};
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
        final uploadId = map['uploadId'];
        final session = _uploadSessions.remove(uploadId);
        if (session == null) {
          return {
            'error': {'code': 'retryable', 'status': 400},
          };
        }
        return _commitBytes(session['chunk'] ?? Uint8List(0));
      case 'abortUpload':
        _uploadSessions.remove(map['uploadId']);
        return {'ok': true};
      case 'delete':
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
      default:
        return {
          'error': {'code': 'invalidMethod'},
        };
    }
  }

  DriveItemMeta _commitBytes(Uint8List bytes) {
    _revisionCounter += 1;
    final id = 'example-${_revisionCounter}';
    final now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    final header = DriveItemMeta(
      id: id,
      path: '/$id.bin',
      name: '$id.bin',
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
    final id = 'seed-${_revisionCounter}';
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
