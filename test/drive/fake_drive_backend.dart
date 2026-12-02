import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// A contract-faithful fake of the harness-documented HTTP drive backend
/// (docs/product-cloud.md, gh-2573): the same status codes, payload shapes
/// and invariants the WT/IT suites run against — sha256 verification,
/// operationId idempotency, 409 base_revision conflicts, 402 quota, 423
/// grace read-only, 401 unauthenticated. Shared by core and flutter_app
/// tests via this file.
final class FakeDriveBackend {
  FakeDriveBackend({
    this.limit = 10000,
    this.token = 'tok-valid',
    this.basePath = '/v1',
  });

  final String token;

  /// The base path the profiles point at (stripped before routing).
  final String basePath;

  /// When armed, every authenticated call returns 401 (expired session).
  bool authExpired = false;

  /// When armed, every write returns 423 grace read-only.
  bool graceReadonly = false;

  int limit;

  final Map<String, _Record> _byPath = {};
  final Map<String, _Record> _byId = {};
  final Map<String, _UploadSession> _sessions = {};
  final Set<String> _committedOperationIds = {};
  int _counter = 0;

  int get usedBytes => _byPath.values.fold<int>(
    0,
    (sum, record) => sum + (record.isFolder ? 0 : record.bytes.length),
  );

  int get fileCount => _byPath.values.where((r) => !r.isFolder).length;

  /// Arms a quota lapse that fires MID-upload: the next PUT bytes stream
  /// past `bytesBeforeLapse`, then the session fails with 402 and the
  /// streamed blob is discarded.
  int? quotaLapseAtBytes;

  http.Client client() => _FakeClient(this);

  // ── request handling ──

  Future<http.StreamedResponse> handle(http.BaseRequest request) async {
    final uri = request.url;
    var path = uri.path;
    if (basePath.isNotEmpty && path.startsWith(basePath)) {
      path = path.substring(basePath.length);
    }
    final authHeader = request.headers['authorization'];
    final body = await _bodyBytes(request);
    final wantsJson =
        request.headers['content-type']?.startsWith('application/json') ??
        false;
    final json = !wantsJson || body.isEmpty
        ? const <String, Object?>{}
        : (jsonDecode(utf8.decode(body)) as Map).cast<String, Object?>();

    // Auth: reads and writes alike carry the session token (AC2).
    final isRead =
        request.method == 'GET' ||
        (request.method == 'DELETE' && path.startsWith('/upload/'));
    if (authHeader != 'Bearer $token') {
      if (!(isRead && authHeader == null)) {
        return _json(401, {
          'error': {'code': 'unauthenticated'},
        });
      }
    }

    // Grace read-only: reads pass, writes fail (documented billing state).
    if (!isRead && graceReadonly) {
      return _json(423, {
        'error': {'code': 'grace_readonly'},
      });
    }

    if (request.method == 'GET') {
      if (path == '/files') return _list(uri);
      if (path == '/storage/quota') {
        return _json(200, {'used': usedBytes, 'limit': limit});
      }
      final idMatch = RegExp(r'^/files/([^/]+)$').firstMatch(path);
      if (idMatch != null) return _meta(idMatch.group(1)!);
      final versions = RegExp(r'^/files/([^/]+)/versions$').firstMatch(path);
      if (versions != null) return _versions(versions.group(1)!);
      final content = RegExp(r'^/files/([^/]+)/content$').firstMatch(path);
      if (content != null) return _content(content.group(1)!, uri);
    }

    if (request.method == 'POST') {
      if (path == '/files/upload') return _openUpload(json, request);
      final rename = RegExp(r'^/files/([^/]+)/rename$').firstMatch(path);
      if (rename != null) {
        return _rename(rename.group(1)!, json);
      }
    }

    if (request.method == 'PUT' && path.startsWith('/upload/')) {
      return _putChunk(path, body);
    }

    if (request.method == 'DELETE') {
      final idMatch = RegExp(r'^/files/([^/]+)$').firstMatch(path);
      if (idMatch != null) return _delete(idMatch.group(1)!, json);
    }

    return _json(404, {
      'error': {'code': 'no_such_endpoint'},
    });
  }

  Future<http.StreamedResponse> _list(Uri uri) async {
    final folder = uri.queryParameters['path'] ?? '/';
    final recursive = uri.queryParameters['recursive'] == 'true';
    final limitParam = int.tryParse(uri.queryParameters['limit'] ?? '');
    final offset = int.tryParse(uri.queryParameters['offset'] ?? '') ?? 0;
    final folders = <String>{};
    for (final record in _byPath.values) {
      if (!record.isFolder) {
        var parent = record.path.substring(0, record.path.lastIndexOf('/') + 1);
        if (!parent.endsWith('/')) parent = '$parent/';
        if (parent == '/') continue;
        folders.add(parent.substring(0, parent.length - 1));
        // materialize intermediate folders too
        var cursor = parent;
        while (cursor.length > 1) {
          cursor = cursor.substring(0, cursor.lastIndexOf('/'));
          if (cursor.isEmpty) break;
          folders.add(cursor);
        }
      }
    }
    final rows = <_Record>[
      ...folders.map(
        (folder) => _Record(
          id: _idFor(folder),
          path: folder,
          isFolder: true,
          bytes: Uint8List(0),
          revision: 'r-folder',
        ),
      ),
      ..._byPath.values,
    ];
    rows.sort((a, b) => a.path.compareTo(b.path));
    final visible = rows.where((record) {
      if (record.path == folder) return false;
      if (!record.path.startsWith(folder == '/' ? '/' : '$folder/')) {
        return false;
      }
      final rest = record.path.substring(folder == '/' ? 0 : folder.length);
      final isDirectChild = !rest.substring(1).contains('/');
      if (record.isFolder) {
        // folder rows appear only as non-recursive direct children
        return !recursive && isDirectChild && rest != '/';
      }
      return recursive || isDirectChild;
    }).toList();
    final rest = visible.skip(offset).toList();
    final page = limitParam == null ? rest : rest.take(limitParam);
    return _json(200, {
      'items': [for (final record in page) record.toJson()],
      'hasMore': rest.length > page.length,
      'total': visible.length,
    });
  }

  String _idFor(String path) =>
      'id-${base64Url.encode(utf8.encode(path)).replaceAll('=', '')}';

  http.StreamedResponse _meta(String id) {
    final record = _byId[id];
    if (record == null) {
      return _json(404, {
        'error': {'code': 'not_found'},
      });
    }
    return _json(200, record.toJson());
  }

  http.StreamedResponse _versions(String id) {
    final record = _byId[id];
    if (record == null) {
      return _json(404, {
        'error': {'code': 'not_found'},
      });
    }
    return _json(200, {
      'versions': [
        for (final entry in record.versions) ...[entry],
      ],
    });
  }

  Future<http.StreamedResponse> _content(String id, Uri uri) async {
    final record = _byId[id];
    if (record == null) {
      return _json(404, {
        'error': {'code': 'not_found'},
      });
    }
    final revision = uri.queryParameters['revision'];
    if (revision != null && revision != record.revision) {
      final historical = record.versions.where(
        (version) => version['revision'] == revision,
      );
      if (historical.isEmpty) {
        return _json(404, {
          'error': {'code': 'not_found'},
        });
      }
      final stored = base64Decode(historical.first['bytes64']! as String);
      return http.StreamedResponse(
        Stream.value(stored),
        200,
        headers: {'content-type': 'application/octet-stream'},
      );
    }
    return http.StreamedResponse(
      Stream.value(record.bytes),
      200,
      headers: {'content-type': 'application/octet-stream'},
    );
  }

  http.StreamedResponse _openUpload(
    Map<String, Object?> json,
    http.BaseRequest request,
  ) {
    final path = json['path'] as String?;
    final size = (json['size'] as num?)?.toInt();
    final sha256 = json['sha256'] as String?;
    final operationId = json['operationId'] as String?;
    if (path == null || size == null || sha256 == null || operationId == null) {
      return _json(400, {
        'error': {'code': 'bad_request'},
      });
    }
    final existing = _byPath[path];
    final baseRevision = json['baseRevision'] as String?;
    if (baseRevision != null && (existing == null)) {
      return _json(409, {
        'error': {'code': 'conflict'},
        'currentRevision': null,
      });
    }
    if (baseRevision != null && existing!.revision != baseRevision) {
      return _json(409, {
        'error': {'code': 'conflict'},
        'currentRevision': existing.revision,
      });
    }
    if (usedBytes + size > limit) {
      return _json(402, {'used': usedBytes, 'limit': limit});
    }
    final sessionId = 's-${++_counter}';
    _sessions[sessionId] = _UploadSession(
      path: path,
      declaredSize: size,
      declaredSha256: sha256,
      operationId: operationId,
    );
    return _json(200, {
      'uploadUrl': 'https://drive.example$basePath/upload/$sessionId',
      'uploadId': sessionId,
    });
  }

  Future<http.StreamedResponse> _putChunk(String path, Uint8List bytes) async {
    final sessionId = path.substring('/upload/'.length);
    final session = _sessions[sessionId];
    if (session == null) {
      return _json(404, {
        'error': {'code': 'unknown_session'},
      });
    }
    // Mid-upload quota lapse (IT-3): discard the streamed blob.
    if (quotaLapseAtBytes != null && bytes.length > quotaLapseAtBytes!) {
      _sessions.remove(sessionId);
      return _json(402, {'used': usedBytes, 'limit': limit});
    }
    if (bytes.length != session.declaredSize) {
      return _json(400, {
        'error': {'code': 'size_mismatch'},
      });
    }
    if (_sha256Hex(bytes) != session.declaredSha256) {
      // Server-verified sha256 — the stream lied about its digest.
      return _json(400, {
        'error': {'code': 'sha_mismatch'},
      });
    }
    final existing = _byPath[session.path];
    // Idempotency: the same operationId with the same payload commits once.
    final priorOp = session.path;
    final isReplay = _committedOperationIds.contains(session.operationId);
    if (isReplay) {
      final record = _byPath[priorOp];
      if (record == null ||
          _sha256Hex(record.bytes) != session.declaredSha256) {
        return _json(409, {
          'error': {'code': 'operation_replayed_with_different_payload'},
        });
      }
      return _json(200, record.toJson());
    }
    _committedOperationIds.add(session.operationId);
    final revision = existing == null
        ? 'r1'
        : 'r${int.parse(existing.revision.substring(1)) + 1}';
    final record = _Record(
      id: existing?.id ?? _idFor(session.path),
      path: session.path,
      isFolder: false,
      bytes: bytes,
      revision: revision,
      sha256: session.declaredSha256,
    );
    if (existing != null) {
      record.versions.addAll(existing.versions);
      record.versions.add({
        'revision': existing.revision,
        'size': existing.bytes.length,
        'modifiedAt': DateTime.utc(2026, 1, 1).toIso8601String(),
        'sha256': existing.sha256,
        'bytes64': base64Encode(existing.bytes),
      });
    }
    _byPath[session.path] = record;
    _byId[record.id] = record;
    _sessions.remove(sessionId);
    return _json(200, record.toJson());
  }

  http.StreamedResponse _rename(String id, Map<String, Object?> json) {
    final record = _byId[id];
    if (record == null) {
      return _json(404, {
        'error': {'code': 'not_found'},
      });
    }
    final ifMatch = json['ifMatch'] as String?;
    if (ifMatch != null && ifMatch != record.revision) {
      return _json(409, {
        'error': {'code': 'conflict'},
        'currentRevision': record.revision,
      });
    }
    final newPath = json['newPath'] as String?;
    if (newPath == null) {
      return _json(400, {
        'error': {'code': 'bad_request'},
      });
    }
    _byPath.remove(record.path);
    final renamed = _Record(
      id: record.id,
      path: newPath,
      isFolder: record.isFolder,
      bytes: record.bytes,
      revision: 'r${int.parse(record.revision.substring(1)) + 1}',
      sha256: record.sha256,
    )..versions.addAll(record.versions);
    _byPath[newPath] = renamed;
    _byId[renamed.id] = renamed;
    return _json(200, renamed.toJson());
  }

  http.StreamedResponse _delete(String id, Map<String, Object?> json) {
    final record = _byId[id];
    if (record == null) {
      return _json(404, {
        'error': {'code': 'not_found'},
      });
    }
    final baseRevision = json['baseRevision'] as String?;
    if (baseRevision != null && baseRevision != record.revision) {
      return _json(409, {
        'error': {'code': 'conflict'},
        'currentRevision': record.revision,
      });
    }
    _byPath.remove(record.path);
    _byId.remove(record.id);
    return _json(204, null);
  }

  Future<Uint8List> _bodyBytes(http.BaseRequest request) async {
    if (request is http.Request) return request.bodyBytes;
    final builder = BytesBuilder();
    await for (final chunk in (request as http.StreamedRequest).finalize()) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  http.StreamedResponse _json(int status, Map<String, Object?>? payload) {
    return http.StreamedResponse(
      Stream.value(utf8.encode(payload == null ? '' : jsonEncode(payload))),
      status,
      headers: {'content-type': 'application/json'},
    );
  }
}

String _sha256Hex(Uint8List bytes) => sha256.convert(bytes).toString();

final class _UploadSession {
  _UploadSession({
    required this.path,
    required this.declaredSize,
    required this.declaredSha256,
    required this.operationId,
  });

  final String path;
  final int declaredSize;
  final String declaredSha256;
  final String operationId;
}

final class _Record {
  _Record({
    required this.id,
    required this.path,
    required this.isFolder,
    required this.bytes,
    required this.revision,
    this.sha256,
  });

  final String id;
  final String path;
  final bool isFolder;
  Uint8List bytes;
  String revision;
  String? sha256;
  final List<Map<String, Object?>> versions = [];

  Map<String, Object?> toJson() => {
    'id': id,
    'path': path,
    'name': path.substring(path.lastIndexOf('/') + 1),
    'isFolder': isFolder,
    'size': bytes.length,
    'revision': revision,
    if (sha256 != null) 'sha256': sha256,
    'modifiedAt': DateTime.utc(2026, 2, 3).toIso8601String(),
  };
}

final class _FakeClient extends http.BaseClient {
  _FakeClient(this.backend);

  final FakeDriveBackend backend;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      backend.handle(request);
}
