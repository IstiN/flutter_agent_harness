import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;

/// TEST FIXTURE ONLY (gh-2573 v4 re-platform) — never a product seam.
///
/// The config-driven HTTP backend was the superseded v2 design: host wire
/// contracts do not belong in the harness (owner: «это не часть Fa знать
/// как хост управляет файлами»). The product-facing seam is the JSR
/// extension bridge (`jsr.ext.drives`, `lib/src/drive/jsr_drive_bridge.dart`);
/// this provider survives strictly as a test fixture exercising the
/// [RemoteDriveProvider] contract against a scripted backend
/// (`test/drive/fake_drive_backend.dart`).
///
/// Credentials flow through [ConnectionCredentials] (per-connection token
/// source, BR4) — the same typedef a JSR-bridge provider sees.

/// The fixture's endpoint contract (baseUrl + path templates + JSON field
/// mapping). Lives in the test tree: the v4 product config
/// (`FaDriveConfig`) carries only `{provider, extensionId, cacheBudgetBytes}`.
final class FixtureHttpDriveConfig {
  const FixtureHttpDriveConfig({
    required this.baseUrl,
    required this.paths,
    this.fieldNames = const {},
  });

  final Uri baseUrl;
  final Map<String, String> paths;
  final Map<String, String> fieldNames;

  String operator [](String logicalName) =>
      fieldNames[logicalName] ?? _defaults[logicalName]!;

  static const _defaults = <String, String>{
    'items': 'items',
    'hasMore': 'hasMore',
    'total': 'total',
    'id': 'id',
    'path': 'path',
    'name': 'name',
    'isFolder': 'isFolder',
    'size': 'size',
    'revision': 'revision',
    'sha256': 'sha256',
    'modifiedAt': 'modifiedAt',
    'uploadUrl': 'uploadUrl',
    'uploadId': 'uploadId',
    'used': 'used',
    'limit': 'limit',
    'versions': 'versions',
    'label': 'label',
    'currentRevision': 'currentRevision',
    'error': 'error',
    'code': 'code',
    'maxBytes': 'maxBytes',
  };

  /// Minimal parse (test helper): accepts the v2-shaped block the scripted
  /// backend tests build.
  static FixtureHttpDriveConfig fromJson(Map<String, Object?> node) {
    final base = Uri.parse(node['baseUrl']! as String);
    final rawPaths = node['paths']! as Map;
    final rawFieldNames = node['fieldNames'];
    return FixtureHttpDriveConfig(
      baseUrl: base,
      paths: rawPaths.map((key, value) => MapEntry(key, value as String)),
      fieldNames: rawFieldNames is Map
          ? rawFieldNames.cast<String, String>()
          : const {},
    );
  }
}

/// The scripted HTTP drive backend (TEST FIXTURE, gh-2573): a
/// [RemoteDriveProvider] driven ENTIRELY by [FixtureHttpDriveConfig] — URL
/// templates + JSON field mapping.
///
/// Protocol fixed by the harness (documented in docs/product-cloud.md):
/// - list pagination: `limit` + `offset` query params, response `items` +
///   `hasMore`;
/// - upload: server-relay two-step — `POST {paths.upload}` (path, size,
///   sha256, baseRevision?, operationId) returns `uploadUrl`, the bytes are
///   streamed to it via `PUT`, the server verifies the sha256; `operationId`
///   is the idempotency key (duplicate replay never duplicates bytes);
/// - every request carries `Authorization: Bearer <session token>` when the
///   injected [ConnectionCredentials] yields one;
/// - errors map by HTTP status: 401/403 → unauthenticated, 402 → quota,
///   404 → not found, 409 → conflict (`currentRevision`), 413 → too large,
///   423 or `grace_readonly` code → grace read-only, 5xx/transport →
///   transient.
final class HttpRemoteDriveProvider implements RemoteDriveProvider {
  HttpRemoteDriveProvider({
    required FixtureHttpDriveConfig config,
    required this._client,
    ConnectionCredentials tokenProvider = _noCredentials,
    this.providerId = 'http-fixture',
  }) : _config = config,
       _tokenProvider = tokenProvider;

  static Future<String?> _noCredentials() async => null;

  final FixtureHttpDriveConfig _config;
  final http.Client _client;
  final ConnectionCredentials _tokenProvider;

  @override
  final String providerId;

  @override
  DriveProviderCapabilities get capabilities =>
      const DriveProviderCapabilities(
        supportsChanges: false,
        supportsVersions: true,
        supportsRename: true,
      );

  /// The scripted backend has no delta endpoint — the engine's
  /// `supportsChanges: false` branch (paginated full re-list) is the only
  /// path that consults this fixture.
  @override
  Future<DriveChangeBatch> changes(String cursor) async {
    throw DriveInvalidResponseError(
      'the HTTP fixture backend has no changes(cursor) endpoint',
    );
  }

  // ── reads ──

  @override
  Future<DriveListResult> list(
    String folderPath, {
    bool recursive = false,
    int? limit,
    int offset = 0,
  }) async {
    DrivePaths.validate(folderPath);
    final response = await _get(
      _url(
        _config.paths['list']!,
        query: {
          'path': [folderPath],
          'recursive': ['$recursive'],
          'limit': ?(limit != null ? ['$limit'] : null),
          if (offset > 0) 'offset': ['$offset'],
        },
      ),
    );
    final body = _decodeJsonObject(response);
    return DriveListResult(
      items: _parseItems(body[_f('items')], context: 'list.items'),
      hasMore: _boolOr(body, 'hasMore', false),
      total: _intOr(body, 'total', null),
    );
  }

  @override
  Future<DriveItemMeta> meta(String id) async {
    _requireId(id);
    final response = await _get(_url(_config.paths['meta']!, segments: {'id': id}));
    return _parseItem(_decodeJsonObject(response), context: 'meta');
  }

  @override
  Future<List<DriveItemVersion>> versions(String id) async {
    _requireId(id);
    final response = await _get(
      _url(_config.paths['versions']!, segments: {'id': id}),
    );
    final body = _decodeJsonObject(response);
    final rawVersions = body[_f('versions')];
    if (rawVersions is! List) {
      throw const DriveInvalidResponseError('versions must be a list');
    }
    return rawVersions.map((raw) {
      if (raw is! Map) {
        throw const DriveInvalidResponseError(
          'versions entries must be objects',
        );
      }
      final version = raw.cast<Object?, Object?>();
      return DriveItemVersion(
        revision: _stringOr(version, 'revision') ?? '',
        size: _intOr(version, 'size', 0)!,
        modifiedAt:
            _dateTimeOr(version, 'modifiedAt') ??
            DateTime.fromMillisecondsSinceEpoch(0),
        sha256: _stringOr(version, 'sha256'),
        label: _stringOr(version, 'label'),
      );
    }).toList();
  }

  @override
  Future<DriveQuota> quota() async {
    final response = await _get(_url(_config.paths['quota']!));
    final body = _decodeJsonObject(response);
    final used = _intOr(body, 'used', null);
    final limit = _intOr(body, 'limit', null);
    if (used == null || limit == null) {
      throw const DriveInvalidResponseError('quota payload needs used/limit');
    }
    return DriveQuota(used: used, limit: limit);
  }

  @override
  Stream<List<int>> download(String id, {String? revision}) async* {
    _requireId(id);
    final request = http.Request(
      'GET',
      _url(
        _config.paths['content']!,
        segments: {'id': id},
        query: {
          if (revision != null) 'revision': [revision],
        },
      ),
    );
    await for (final chunk in _sendStream(request)) {
      yield chunk;
    }
  }

  // ── writes ──

  @override
  Future<DriveUploadHandle> openUpload(DriveUploadIntent intent) async {
    final response = await _post(_url(_config.paths['upload']!), {
      'path': intent.path,
      'size': intent.size,
      'sha256': intent.sha256,
      'operationId': intent.operationId,
      if (intent.baseRevision != null) 'baseRevision': intent.baseRevision,
    });
    final body = _decodeJsonObject(response);
    final uploadUrl = _stringOr(body, 'uploadUrl');
    if (uploadUrl == null) {
      throw const DriveInvalidResponseError(
        'openUpload needs a usable uploadUrl',
      );
    }
    final parsed = Uri.tryParse(uploadUrl);
    // A backend-supplied URL must stay on the configured origin: the PUT
    // carries the connection's Bearer token, so a hostile/compromised
    // backend response must never redirect it to another host (v4 BR
    // review on the superseded design; the fixture keeps the guard so the
    // scripted-backend suite still pins the contract).
    if (parsed == null ||
        !parsed.hasScheme ||
        parsed.scheme != _config.baseUrl.scheme ||
        parsed.host != _config.baseUrl.host ||
        parsed.port != _config.baseUrl.port) {
      throw DriveInvalidResponseError(
        'openUpload uploadUrl must stay on the configured origin '
        '(got: $uploadUrl)',
      );
    }
    return _HttpUploadHandle(
      provider: this,
      uploadUrl: parsed,
      uploadId: _stringOr(body, 'uploadId'),
      intent: intent,
    );
  }

  @override
  Future<DriveItemMeta> rename(
    String id,
    String newPath, {
    String? ifMatch,
  }) async {
    _requireId(id);
    DrivePaths.validate(newPath);
    final response = await _post(
      _url(_config.paths['rename']!, segments: {'id': id}),
      {'newPath': newPath, 'ifMatch': ?ifMatch},
    );
    return _parseItem(_decodeJsonObject(response), context: 'rename');
  }

  @override
  Future<void> delete(String id, {String? baseRevision}) async {
    _requireId(id);
    final request =
        http.Request('DELETE', _url(_config.paths['delete']!, segments: {'id': id}))
          ..headers['content-type'] = 'application/json'
          ..bodyBytes = utf8.encode(
            jsonEncode({'baseRevision': ?baseRevision}),
          );
    await _sendRequest(request);
  }

  // ── plumbing ──

  /// Resolved field-name lookup: profile override, else the harness default.
  String _f(String logicalName) => _config.fieldNames[logicalName];

  String? _stringOr(Map<Object?, Object?> map, String logicalName) {
    final value = map[_f(logicalName)];
    return value is String && value.isNotEmpty ? value : null;
  }

  int? _intOr(Map<Object?, Object?> map, String logicalName, int? fallback) {
    final value = map[_f(logicalName)];
    return value is int ? value : (value is num ? value.toInt() : fallback);
  }

  bool _boolOr(Map<Object?, Object?> map, String logicalName, bool fallback) {
    final value = map[_f(logicalName)];
    return value is bool ? value : fallback;
  }

  DateTime? _dateTimeOr(Map<Object?, Object?> map, String logicalName) {
    final value = map[_f(logicalName)];
    if (value is! String || value.isEmpty) return null;
    return DateTime.tryParse(value);
  }

  Future<Map<String, String>> _authHeaders() async {
    final token = await _tokenProvider();
    return token == null || token.isEmpty
        ? const {}
        : {'authorization': 'Bearer $token'};
  }

  Future<http.Response> _get(Uri uri) async {
    final request = http.Request('GET', uri);
    return _sendRequest(request);
  }

  Future<http.Response> _post(Uri uri, Map<String, Object?> payload) {
    final request = http.Request('POST', uri)
      ..bodyBytes = utf8.encode(jsonEncode(payload))
      ..headers['content-type'] = 'application/json';
    return _sendRequest(request);
  }

  Future<http.Response> _sendRequest(http.Request request) async {
    request.headers.addAll(await _authHeaders());
    http.Response response;
    try {
      response = await http.Response.fromStream(await _client.send(request));
    } catch (error) {
      // Transport-level failure (offline, DNS, CORS) — the offline-state
      // UI, never a crash (E5).
      throw DriveTransientError(null, 'provider unreachable: $error');
    }
    _throwForStatus(response.statusCode, _tryDecode(response.body));
    return response;
  }

  Stream<List<int>> _sendStream(http.BaseRequest request) async* {
    final response = await _sendRaw(request);
    yield* response.stream;
  }

  Future<http.StreamedResponse> _sendRaw(http.BaseRequest request) async {
    request.headers.addAll(await _authHeaders());
    http.StreamedResponse response;
    try {
      response = await _client.send(request);
    } catch (error) {
      throw DriveTransientError(null, 'provider unreachable: $error');
    }
    if (response.statusCode >= 300) {
      String? payload;
      try {
        payload = await response.stream.bytesToString();
      } on Exception {
        payload = null;
      }
      _throwForStatus(response.statusCode, _tryDecode(payload));
    }
    return response;
  }

  Map<Object?, Object?> _decodeJsonObject(http.Response response) {
    final decoded = _tryDecode(response.body);
    if (decoded is! Map) {
      throw DriveInvalidResponseError(
        'expected a JSON object, got status ${response.statusCode}',
      );
    }
    return decoded.cast<Object?, Object?>();
  }

  Uri _url(
    String template, {
    Map<String, String> segments = const {},
    Map<String, List<String>> query = const {},
  }) {
    var path = template;
    for (final entry in segments.entries) {
      path = path.replaceAll(
        '{${entry.key}}',
        Uri.encodeComponent(entry.value),
      );
    }
    final base = _config.baseUrl;
    return Uri(
      scheme: base.scheme,
      host: base.host,
      port: base.hasPort ? base.port : null,
      path: '${base.path}$path',
      queryParameters: query.isEmpty ? null : query,
    );
  }

  void _requireId(String id) {
    if (id.isEmpty) throw ArgumentError.value(id, 'id');
  }

  Object? _tryDecode(String? text) {
    if (text == null || text.isEmpty) return null;
    try {
      return jsonDecode(text);
    } on FormatException {
      return null;
    }
  }

  /// Typed decode of a raw commit body (BR5/AC9): invalid UTF-8 bytes and
  /// non-JSON payloads surface as [DriveInvalidResponseError] — never a
  /// raw untyped exception escaping into the outbox replay.
  Map<Object?, Object?> _decodeCommitBody(List<int> bytes) {
    final Object? decoded;
    try {
      decoded = _tryDecode(utf8.decode(bytes, allowMalformed: false));
    } on FormatException {
      throw const DriveInvalidResponseError(
        'upload commit body is not valid UTF-8',
      );
    }
    if (decoded is! Map) {
      throw const DriveInvalidResponseError(
        'upload commit must return a JSON object',
      );
    }
    return decoded.cast<Object?, Object?>();
  }

  /// The single place HTTP status → typed error mapping lives.
  void _throwForStatus(int statusCode, Object? body) {
    if (statusCode >= 200 && statusCode < 300) return;
    final envelope = body is Map
        ? body.cast<Object?, Object?>()
        : const <Object?, Object?>{};
    final errorNode = envelope[_f('error')];
    final code = errorNode is Map
        ? errorNode.cast<Object?, Object?>()[_f('code')]?.toString()
        : null;
    if (code == 'grace_readonly') {
      throw const DriveGraceReadonlyError();
    }
    switch (statusCode) {
      case 401:
      case 403:
        throw const DriveUnauthenticatedError();
      case 402:
        throw DriveQuotaExceededError(
          _intOr(envelope, 'used', 0)!,
          _intOr(envelope, 'limit', 0)!,
        );
      case 404:
        throw DriveNotFoundError('');
      case 409:
        throw DriveConflictError(_stringOr(envelope, 'currentRevision') ?? '');
      case 413:
        throw DriveTooLargeError(_intOr(envelope, 'maxBytes', null));
      case 423:
        throw const DriveGraceReadonlyError();
      case 429:
      case >= 500:
        throw DriveTransientError(statusCode);
      default:
        throw DriveInvalidResponseError('unexpected status $statusCode');
    }
  }

  List<DriveItemMeta> _parseItems(Object? raw, {required String context}) {
    if (raw is! List) {
      throw DriveInvalidResponseError('$context must be a list');
    }
    return raw
        .map(
          (entry) => _parseItem(
            entry is Map ? entry.cast<Object?, Object?>() : null,
            context: context,
          ),
        )
        .toList();
  }

  DriveItemMeta _parseItem(
    Map<Object?, Object?>? item, {
    required String context,
  }) {
    if (item == null) {
      throw DriveInvalidResponseError('$context entry must be an object');
    }
    final id = _stringOr(item, 'id');
    final path = _stringOr(item, 'path');
    if (id == null || path == null) {
      throw DriveInvalidResponseError('$context needs id and path');
    }
    final revision = _stringOr(item, 'revision');
    if (revision == null) {
      throw DriveInvalidResponseError('$context needs a revision');
    }
    final name = _stringOr(item, 'name') ?? _baseName(path);
    return DriveItemMeta(
      id: id,
      path: path,
      name: name,
      isFolder: _boolOr(item, 'isFolder', false),
      size: _intOr(item, 'size', 0)!,
      revision: revision,
      sha256: _stringOr(item, 'sha256'),
      modifiedAt: _dateTimeOr(item, 'modifiedAt'),
    );
  }

  static String _baseName(String path) {
    final slash = path.lastIndexOf('/');
    return slash < 0 ? path : path.substring(slash + 1);
  }
}

/// One PUT-streaming upload session created by
/// [HttpRemoteDriveProvider.openUpload].
final class _HttpUploadHandle implements DriveUploadHandle {
  _HttpUploadHandle({
    required this._provider,
    required this.uploadUrl,
    required this.uploadId,
    required this.intent,
  });

  final HttpRemoteDriveProvider _provider;
  final Uri uploadUrl;
  final String? uploadId;
  final DriveUploadIntent intent;
  bool _aborted = false;

  @override
  Future<DriveItemMeta> upload(Stream<List<int>> body) async {
    if (_aborted) {
      throw StateError('upload already aborted');
    }
    final request = http.StreamedRequest('PUT', uploadUrl)
      ..headers['content-type'] = 'application/octet-stream'
      ..contentLength = intent.size;
    unawaited(
      request.sink
          .addStream(body)
          .then(
            (_) => request.sink.close(),
            onError: (Object error) => request.sink.close(),
          ),
    );
    final builder = BytesBuilder();
    await for (final chunk in _provider._sendStream(request)) {
      builder.add(chunk);
    }
    final decoded = _provider._decodeCommitBody(builder.takeBytes());
    return _provider._parseItem(
      decoded.cast<Object?, Object?>(),
      context: 'upload.commit',
    );
  }

  @override
  Future<void> abort() async {
    _aborted = true;
    if (uploadId == null) return;
    try {
      final request = http.Request(
        'DELETE',
        uploadUrl.replace(queryParameters: {'uploadId': uploadId}),
      );
      await _provider._client.send(request);
    } catch (_) {
      // Best-effort discard — offline aborts stay silent.
    }
  }
}
