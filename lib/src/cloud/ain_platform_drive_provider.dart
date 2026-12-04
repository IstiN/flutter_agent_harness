import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:typed_data';

import 'drive_contract.dart';

/// Injected HTTP transport for [AinPlatformDriveProvider]. `lib/` stays
/// web-compilable (no dart:io / no forced package:http dependency); the host
/// wires its own client (package:http on Flutter, fetch on web).
typedef DriveHttpTransport =
    Future<DriveHttpResponse> Function(DriveHttpRequest request);

/// One listing page: items plus the platform's `next_cursor` — the cursor
/// travels with the page (gh-2618 review: never shared mutable state).
typedef _Page = ({List<RemoteDriveItem> items, String? nextCursor});

/// A minimal HTTP request description.
final class DriveHttpRequest {
  const DriveHttpRequest({
    required this.method,
    required this.url,
    this.headers = const {},
    this.body,
  });

  final String method;
  final Uri url;
  final Map<String, String> headers;
  final List<int>? body;

  @override
  String toString() => '$method $url';
}

/// A minimal HTTP response description.
final class DriveHttpResponse {
  const DriveHttpResponse(
    this.statusCode, {
    this.body = const [],
    this.headers = const {},
  });

  final int statusCode;
  final List<int> body;
  final Map<String, String> headers;

  String get bodyAsText => utf8.decode(body, allowMalformed: true);
}

/// gh-2618: the AIN-platform `DriveSyncProvider` in pure Dart (no JSR
/// worker). Routes (ticket contract):
/// - `GET  /drive/files?prefix=&limit=&cursor=` — listing
/// - `GET  /drive/files?path=` — resolve one item (and its id)
/// - `GET  /drive/files/:id/content` — download
/// - `POST /drive/files` then `PUT /drive/files/:id/content` — conditional
///   upload (409/412 → [DriveErrorKind.preconditionFailed] → engine conflict)
/// - `DELETE /drive/files/:id` — tombstone
/// - `GET  /drive/changes?cursor=` — change feed; until the platform card
///   ships, a 404 falls back to a full listing with `include_deleted=1`,
///   capped at [fallbackChangesCap] (exceeding it fails typed-transient with
///   "cursor required", E4).
/// - `GET  /drive/quota` — quota band (via [remainingQuotaBytes]).
///
/// Auth rides the AIN session token from `networkSessions` (wire contract
/// E7, memory-only): `Authorization: Bearer <token>`. With no token the
/// provider fails typed-reauth WITHOUT any network call — signed out means
/// zero network (AC8 exfiltration gate).
final class AinPlatformDriveProvider implements DriveSyncProvider {
  AinPlatformDriveProvider({
    required this.endpoint,
    Future<String?> Function()? sessionTokenProvider,
    required this.transport,
    this.maxFileBytes = defaultMaxFileBytes,
    this.fallbackChangesCap = 10000,
    Object? fixedSessionToken = _deriveFromProviderFn,
  }) : sessionTokenProvider = fixedSessionToken == _deriveFromProviderFn
           ? (sessionTokenProvider ?? (() async => null))
           : (() async => fixedSessionToken as String?),
       _driveRoot = DrivePath.parse('/drive');

  /// Sentinel: derive the session token from the [sessionTokenProvider]
  /// function (the normal production wiring).
  static const _deriveFromProviderFn = Object();

  /// The `/platform/v1` base URL (HTTPS, host-pinned by the product profile).
  final Uri endpoint;
  final Future<String?> Function() sessionTokenProvider;
  final DriveHttpTransport transport;
  final int maxFileBytes;

  /// Upper bound for the full-listing changes fallback (ticket: 10 000).
  final int fallbackChangesCap;

  /// AIN platform per-file cap (ticket #2618 / AIN card: 4 GiB — the real
  /// upload gate is the account quota surfaced as `quotaExceeded`, never a
  /// small fixed cap; files above the platform cap stay local-only with
  /// the `tooLargeForDrive` badge).
  static const defaultMaxFileBytes = 4 * 1024 * 1024 * 1024;

  final DrivePath _driveRoot;

  @override
  String get providerId => 'ain-platform';

  @override
  DriveCapabilities get capabilities => DriveCapabilities(
    deltaCursors: false,
    conditionalWrites: true,
    revisions: true,
    hashes: true,
    // The v1 platform routes expose no atomic move: rename capture is
    // upload+delete via the engine queue.
    move: false,
    trash: false,
    maxFileBytes: maxFileBytes,
  );

  // ── listing / item resolution ──

  @override
  Future<DriveResult<List<RemoteDriveItem>>> list(
    DriveListRequest request,
  ) async {
    final url = _route('/drive/files', {
      'prefix': _platformPath(request.path),
      if (request.cursor != null) 'cursor': request.cursor!,
    });
    final page = await _mapPage(_get(url));
    if (!page.isOk) return DriveResult.failure(page.error!);
    return DriveResult.ok(page.value!.items);
  }

  @override
  Future<DriveResult<RemoteDriveItem>> get(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    final page = await _mapPage(
      _get(_route('/drive/files', {'path': _platformPath(path)})),
    );
    if (!page.isOk) {
      return DriveResult.failure(page.error!);
    }
    final items = page.value!.items;
    if (items.isEmpty) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.notFound,
          'no drive item for path',
        ),
      );
    }
    return DriveResult.ok(items.first);
  }

  @override
  Future<DriveResult<RemoteDriveDownload>> download(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    final item = await get(scope, path);
    if (!item.isOk) {
      return DriveResult.failure(item.error!);
    }
    // One cache read — `_rawId` and `_idFromItem` walk the same map and
    // `get()` above already populated it (gh-2618 digest).
    final id = await _rawId(path);
    if (id == null) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.invalidResponse,
          'drive item carries no id',
        ),
      );
    }
    final response = await _get(_route('/drive/files/$id/content'));
    if (!response.isOk) {
      return DriveResult.failure(response.error!);
    }
    return DriveResult.ok(
      RemoteDriveDownload(
        item: item.value!,
        bytes: Uint8List.fromList(response.value!),
      ),
    );
  }

  // ── conditional mutation ──

  @override
  Future<DriveResult<RemoteDriveItem>> upload(
    DriveUploadRequest request,
  ) async {
    final headers = <String, String>{'idempotency-key': request.operationId};
    final created = await _send(
      'POST',
      _route('/drive/files'),
      headers: headers,
      body: utf8.encode(
        jsonEncode({
          'path': _platformPath(request.path),
          'size': request.bytes.length,
          'sha256': request.sha256,
          'content_type': request.contentType,
          if (request.baseRevision != null)
            'base_revision': request.baseRevision,
        }),
      ),
      expectJson: true,
    );
    if (!created.isOk) return DriveResult.failure(created.error!);
    final createdJson = jsonDecode(utf8.decode(created.value!)) as Map;
    final id = createdJson['id'] as String?;
    final pendingRevision = createdJson['revision'] as String?;
    if (id == null || pendingRevision == null) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.invalidResponse,
          'drive upload did not open a pending revision',
        ),
      );
    }
    final written = await _send(
      'PUT',
      _route('/drive/files/$id/content'),
      headers: {
        ...headers,
        'content-type': request.contentType,
        'if-match': pendingRevision,
      },
      body: request.bytes,
      expectJson: true,
    );
    if (!written.isOk) return DriveResult.failure(written.error!);
    return _itemFromJsonBody(written.value!, request.path);
  }

  @override
  Future<DriveResult<RemoteDriveItem>> delete(
    DriveDeleteRequest request,
  ) async {
    final item = await get(request.scope, request.path);
    if (!item.isOk) return DriveResult.failure(item.error!);
    // `_rawId` and the item lookup hit the same id cache — one read, no
    // duplicated map walk (gh-2618 digest).
    final id = await _rawId(request.path);
    if (id == null) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.invalidResponse,
          'drive item carries no id',
        ),
      );
    }
    final response = await _send(
      'DELETE',
      _route('/drive/files/$id', {
        if (request.baseRevision != null)
          'base_revision': request.baseRevision!,
      }),
      expectJson: true,
    );
    if (!response.isOk) return DriveResult.failure(response.error!);
    return _itemFromJsonBody(response.value!, request.path);
  }

  @override
  Future<DriveResult<DriveChangesPage>> changes(
    DriveChangesRequest request,
  ) async {
    final direct = await _mapPage(
      _get(
        _route('/drive/changes', {
          if (request.cursor != null) 'cursor': request.cursor!,
        }),
      ),
    );
    if (direct.isOk) {
      // gh-2618 review: the cursor rides the PAGE, never shared mutable
      // state — an overlapping hydrate/list on the same instance used to
      // overwrite the field between this call's fetch and its read.
      return DriveResult.ok(
        DriveChangesPage(
          items: direct.value!.items,
          nextCursor: direct.value!.nextCursor,
        ),
      );
    }
    if (direct.error!.kind != DriveErrorKind.notFound) {
      return DriveResult.failure(direct.error!);
    }
    // Fallback: full metadata listing diffed by revision/updated_at with
    // tombstones included, capped (E4).
    final items = <RemoteDriveItem>[];
    var cursor = request.cursor;
    while (true) {
      final query = <String, String>{'include_deleted': '1', 'limit': '500'};
      if (cursor != null) query['cursor'] = cursor;
      final page = await _mapPage(_get(_route('/drive/files', query)));
      if (!page.isOk) return DriveResult.failure(page.error!);
      items.addAll(page.value!.items);
      if (items.length > fallbackChangesCap) {
        return const DriveResult.failure(
          DriveProviderException(
            DriveErrorKind.transient,
            'cursor required: drive listing exceeded the fallback cap; '
            'retry after the platform changes endpoint lands',
          ),
        );
      }
      cursor = page.value!.nextCursor;
      if (cursor == null) break;
    }
    return DriveResult.ok(DriveChangesPage(items: items));
  }

  /// gh-2618 quota band: `GET /drive/quota` → remaining bytes. Uploads that
  /// fail with the platform `quota_exceeded` code surface the typed
  /// [DriveErrorKind.quotaExceeded] state (E6) — never a dropped file.
  Future<DriveResult<int>> remainingQuotaBytes(DriveMountScope scope) async {
    final response = await _get(_route('/drive/quota'));
    if (!response.isOk) return DriveResult.failure(response.error!);
    final json = jsonDecode(utf8.decode(response.value!));
    if (json is! Map ||
        json['used_bytes'] is! num ||
        json['limit_bytes'] is! num) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.invalidResponse,
          'quota response missing used_bytes/limit_bytes',
        ),
      );
    }
    return DriveResult.ok(
      (json['limit_bytes'] as num).toInt() -
          (json['used_bytes'] as num).toInt(),
    );
  }

  // ── plumbing ──

  Uri _route(String path, [Map<String, String> query = const {}]) {
    final base = endpoint.toString().endsWith('/')
        ? endpoint.toString().substring(0, endpoint.toString().length - 1)
        : endpoint.toString();
    return Uri.parse(
      '$base$path',
    ).replace(queryParameters: query.isEmpty ? null : query);
  }

  String _platformPath(DrivePath path) {
    final root = _driveRoot.absolute;
    final absolute = path.absolute;
    return absolute == root ? '' : absolute.substring(root.length + 1);
  }

  /// path → platform id, populated by [`_itemFromJson`]. Capped: an
  /// unbounded map over a long-lived session is a slow leak (gh-2618
  /// digest) — the oldest entries (insertion order) drop first; a dropped
  /// id costs one extra `get` to re-resolve, never correctness.
  static const _idCacheCap = 512;

  final _lastIds = <String, String>{};

  void _rememberId(String pathKey, String id) {
    while (_lastIds.length >= _idCacheCap) {
      _lastIds.remove(_lastIds.keys.first);
    }
    _lastIds[pathKey] = id;
  }

  Future<String?> _rawId(DrivePath path) async => _lastIds[path.absolute];

  Future<DriveResult<List<int>>> _get(Uri url) =>
      _send('GET', url, expectJson: false);

  Future<DriveResult<List<int>>> _send(
    String method,
    Uri url, {
    Map<String, String> headers = const {},
    List<int>? body,
    required bool expectJson,
  }) async {
    final bearer = await sessionTokenProvider();
    if (bearer == null || bearer.isEmpty) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.providerReauthRequired,
          'no AIN session token — signed out',
        ),
      );
    }
    DriveHttpResponse response;
    try {
      response = await transport(
        DriveHttpRequest(
          method: method,
          url: url,
          headers: {...headers, 'authorization': 'Bearer $bearer'},
          body: body,
        ),
      );
    } on Object catch (error) {
      return DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.transient,
          'drive transport failed: $error',
          cause: error,
        ),
      );
    }
    final failure = _failureFor(response, bearer);
    if (failure != null) return DriveResult.failure(failure);
    if (expectJson && response.body.isNotEmpty) {
      try {
        jsonDecode(utf8.decode(response.body));
      } on FormatException {
        return const DriveResult.failure(
          DriveProviderException(
            DriveErrorKind.invalidResponse,
            'drive response is not valid JSON',
          ),
        );
      }
    }
    return DriveResult.ok(response.body);
  }

  /// One listing page: items plus the platform's `next_cursor`.
  ///
  /// gh-2618 review: the cursor travels WITH the page instead of an
  /// instance field — `_nextCursor` used to be overwritten by any
  /// overlapping call (a hydrate's `list` mid-`changes`) between fetch
  /// and read, silently skipping a feed page.
  Future<DriveResult<_Page>> _mapPage(
    Future<DriveResult<List<int>>> response,
  ) async {
    final resolved = await response;
    if (!resolved.isOk) return DriveResult.failure(resolved.error!);
    Object? json;
    try {
      json = jsonDecode(utf8.decode(resolved.value!));
    } on FormatException {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.invalidResponse,
          'drive response is not valid JSON',
        ),
      );
    }
    if (json is! Map || json['items'] is! List) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.invalidResponse,
          'drive page response missing items',
        ),
      );
    }
    final nextCursor = json['next_cursor'] as String?;
    final items = <RemoteDriveItem>[];
    for (final raw in json['items'] as List) {
      if (raw is! Map) continue;
      try {
        items.add(_itemFromJson(raw));
      } on DrivePathMalformedException catch (error) {
        // I4: a hostile/malformed remote path is rejected item-wise and
        // skipped — the page stays well-formed, the escape never lands.
        _logSkip('invalid drive item path: $error');
      } on DriveItemPendingException {
        // UT-MAP-1: `pending` items are opened uploads — not yet ready,
        // not surfaced as drive entries.
      } on FormatException {
        _logSkip('invalid drive item path');
      }
    }
    return DriveResult.ok((items: items, nextCursor: nextCursor));
  }

  RemoteDriveItem _itemFromJson(Map raw) {
    // Item-wise validation (I4/UT-PATH-1): a hostile or malformed path never
    // leaves this method — the item is skipped, the page stays well-formed.
    final platformPath = raw['path'];
    if (platformPath is! String || platformPath.isEmpty) {
      throw const DrivePathMalformedException();
    }
    final pending = raw['pending'];
    if (pending is bool && pending) {
      throw const DriveItemPendingException();
    }
    final drivePath = DrivePath.parse('${_driveRoot.absolute}/$platformPath');
    final deletedAt = raw['deleted_at'];
    final updatedAt = raw['updated_at'];
    final id = raw['id'];
    if (id is String) _rememberId(drivePath.absolute, id);
    return RemoteDriveItem(
      path: drivePath,
      revision: raw['revision'] as String?,
      sha256: raw['sha256'] as String?,
      size: raw['size'] is num ? (raw['size'] as num).toInt() : 0,
      modifiedAt: updatedAt is String
          ? DateTime.tryParse(updatedAt)?.toUtc() ?? DateTime.utc(1970)
          : DateTime.utc(1970),
      isDirectory: raw['is_directory'] == true,
      deleted: deletedAt is String && deletedAt.isNotEmpty,
      mime: raw['mime'] as String?,
    );
  }

  Future<DriveResult<RemoteDriveItem>> _itemFromJsonBody(
    List<int> body,
    DrivePath fallbackPath,
  ) async {
    Object? json;
    try {
      json = jsonDecode(utf8.decode(body));
    } on FormatException {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.invalidResponse,
          'drive response is not valid JSON',
        ),
      );
    }
    if (json is! Map) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.invalidResponse,
          'drive item response is not an object',
        ),
      );
    }
    try {
      return DriveResult.ok(_itemFromJson(json));
    } on DrivePathMalformedException {
      return DriveResult.ok(
        RemoteDriveItem(
          path: fallbackPath,
          revision: json['revision'] as String?,
          sha256: json['sha256'] as String?,
          size: json['size'] is num ? (json['size'] as num).toInt() : 0,
          modifiedAt: DateTime.utc(1970),
          mime: json['mime'] as String?,
        ),
      );
    }
  }

  /// gh-2618 review (E6/UT-SECRET-1): the echoed body is platform- or
  /// attacker-controlled and reaches the durable `DriveWorkspaceSnapshot`
  /// (`providerDetails`) and the UI (`lastError`) — redact token material
  /// (the session token, `Bearer …` headers, JWT shapes) and bound the
  /// length, the same bar the JSR bridge's `_redactError` applies.
  DriveProviderException? _failureFor(
    DriveHttpResponse response,
    String bearer,
  ) {
    final status = response.statusCode;
    if (status >= 200 && status < 300) return null;
    final kind = switch (status) {
      401 => DriveErrorKind.providerReauthRequired,
      403 when response.bodyAsText.contains('quota_exceeded') =>
        DriveErrorKind.quotaExceeded,
      404 => DriveErrorKind.notFound,
      409 || 412 => DriveErrorKind.preconditionFailed,
      429 => DriveErrorKind.rateLimited,
      >= 500 => DriveErrorKind.transient,
      _ => DriveErrorKind.permanent,
    };
    return DriveProviderException(
      kind,
      'drive $status: ${_redactBody(response.bodyAsText, bearer)}',
      statusCode: status,
    );
  }

  /// Bounds and sanitizes a server-provided error body before it can be
  /// persisted: the session token, `Bearer <secret>` headers and JWT
  /// (`eyJ…`) blobs never survive; the echo is capped at 200 chars.
  static String _redactBody(String body, String bearer) {
    var text = body.trim();
    if (bearer.isNotEmpty) {
      text = text.replaceAll(bearer, '[redacted:session-token]');
    }
    text = text.replaceAll(
      RegExp(r'Bearer\s+[A-Za-z0-9._~+/=-]+'),
      'Bearer [redacted]',
    );
    text = text.replaceAll(
      RegExp(r'eyJ[A-Za-z0-9_-]{4,}(?:\.[A-Za-z0-9_-]+){0,2}'),
      '[redacted:jwt]',
    );
    if (text.length > 200) text = '${text.substring(0, 200)}…';
    return text;
  }
}

void _logSkip(String message) {
  developer.log(message, name: 'fa.drive', level: 900);
}

final class DrivePathMalformedException implements Exception {
  const DrivePathMalformedException();
}

final class DriveItemPendingException implements Exception {
  const DriveItemPendingException();
}
