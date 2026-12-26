// Copyright (c) 2026, the Flutter Agent Harness authors.
// Please see the AUTHORS file for details. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../drive/drive_provider.dart';
import '../drive/jsr_drive_bridge.dart';
import 'drive_contract.dart';

/// Thin [DriveSyncProvider] adapter over the JSR extension bridge — the
/// gh-2618 owner architecture amendment. Fa core holds NO product logic:
/// the `ain-drive` JSR extension (deployed ain #205) owns the HTTP to
/// `/platform/v1/drive/*`, the platform JSON mapping, quota and credentials.
/// This class only translates the lazy-sync seam onto the registered
/// extension methods through [JsrBridgeRemoteDriveProvider], which carries
/// the BR4 per-call token delivery and the typed-error/redaction contract
/// (E5/E6) — so attacker-controlled payloads enter Fa only as validated
/// contract shapes.
///
/// The extension declares its methods in the registration descriptor;
/// `changes` lands with ain #217 — until then the adapter falls back to a
/// capped full listing (the same E4 behavior the platform client had).
final class JsrDriveSyncProvider
    implements DriveSyncProvider, DriveAppendProvider {
  JsrDriveSyncProvider({
    required JsrDriveProviderRegistration registration,
    ConnectionCredentials? credentials,
    int? maxFileBytes,
  }) : _maxFileBytes = maxFileBytes ?? defaultMaxFileBytes,
       _bridge = JsrBridgeRemoteDriveProvider(
         registration: registration,
         credentials: credentials ?? _noCredentials,
       ),
       _supportsChanges =
           registration.capabilities.supportsChanges &&
           registration.methods.contains('changes'),
       _supportsVersions = registration.capabilities.supportsVersions;

  /// The extension namespace root in the sync contract's `/drive` space.
  static const String driveRoot = '/drive';

  /// E4: a full-listing fallback beyond this many entries fails typed
  /// transient instead of silently paginating forever (ain #217 adds
  /// `changes`).
  static const int fallbackChangesCap = 1000;

  /// The default upload ceiling: the AIN platform quota is the real gate
  /// (4 GiB per file); the extension/platform contract overrides this via
  /// its descriptor when the host wires one.
  static const int defaultMaxFileBytes = 4 * 1024 * 1024 * 1024;

  static Future<String?> _noCredentials() async => null;

  final JsrBridgeRemoteDriveProvider _bridge;
  final bool _supportsChanges;
  final bool _supportsVersions;
  int _maxFileBytes;

  /// R4 (gh-2631 review PRRT_…D26Y): the wire-time extension quota seeds
  /// the REAL upload ceiling (`GET /drive/quota` → `max_file_bytes`).
  /// Until the call lands, the capabilities carry the substrate default.
  set maxFileBytes(int bytes) {
    if (bytes <= 0) return;
    _maxFileBytes = bytes;
  }

  /// The extension's storage quota (`used`/`limit` ints) — the wiring
  /// calls it once at wire time to seed [maxFileBytes] and the binding
  /// readiness; typed DriveProviderErrors surface as-is (offline, 402).
  Future<DriveQuota> quota() => _bridge.quota();

  /// Drive-relative path → extension id (the extension seam is id-based;
  /// the sync seam is path-based — this resolution is generic plumbing,
  /// fed by every listing and change page).
  final Map<String, String> _idByPath = {};

  @override
  String get providerId => _bridge.providerId;

  @override
  DriveCapabilities get capabilities => DriveCapabilities(
    deltaCursors: _supportsChanges,
    conditionalWrites: true,
    revisions: _supportsVersions,
    hashes: true,
    move: false,
    trash: false,
    maxFileBytes: _maxFileBytes,
  );

  // ── seam → extension translation ──

  @override
  Future<DriveResult<List<RemoteDriveItem>>> list(
    DriveListRequest request,
  ) async {
    final extensionPath = _extensionPath(request.path);
    try {
      // The platform caps a page (100 items). Everything past that used to
      // be truncated SILENTLY: once the cloud held more than a page, the
      // second device saw only the first page and treated the rest of its
      // sessions as absent (owner report — two devices, 0 sessions). Page
      // until a short page, with a hard stop so a misbehaving backend can
      // never spin here.
      final items = await listDrivePages(
        (offset, pageSize) => _bridge.list(
          extensionPath,
          recursive: true,
          limit: pageSize,
          offset: offset,
        ),
        pageSize: _listPageSize,
        maxPages: _maxListPages,
      );
      return DriveResult.ok(_itemsFromMetas(items));
    } on DriveProviderError catch (error) {
      return DriveResult.failure(_failureFor(error));
    }
  }

  /// The page size the platform honours; a short page means the end.
  static const int _listPageSize = 100;

  /// Hard stop for the paging loop (200 pages = 20k entries).
  static const int _maxListPages = 200;

  @override
  Future<DriveResult<RemoteDriveItem>> get(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    try {
      final id = await _requireId(_extensionPath(path));
      return DriveResult.ok(_itemFromMeta(await _bridge.meta(id)));
    } on DriveProviderError catch (error) {
      return DriveResult.failure(_failureFor(error));
    }
  }

  @override
  Future<DriveResult<RemoteDriveDownload>> download(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    try {
      final id = await _requireId(_extensionPath(path));
      final meta = await _bridge.meta(id);
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in _bridge.download(id)) {
        buffer.add(chunk);
      }
      return DriveResult.ok(
        RemoteDriveDownload(
          item: _itemFromMeta(meta),
          bytes: buffer.takeBytes(),
        ),
      );
    } on DriveProviderError catch (error) {
      return DriveResult.failure(_failureFor(error));
    }
  }

  @override
  Future<DriveResult<RemoteDriveItem>> upload(
    DriveUploadRequest request,
  ) async {
    final extensionPath = _extensionPath(request.path);
    try {
      final handle = await _bridge.openUpload(
        DriveUploadIntent(
          path: extensionPath,
          size: request.bytes.length,
          sha256: request.sha256,
          operationId: request.operationId,
          baseRevision: request.baseRevision,
        ),
      );
      try {
        final meta = await handle.upload(
          Stream<List<int>>.value(request.bytes),
        );
        _cache(_absoluteOf(extensionPath), meta.id);
        return DriveResult.ok(_itemFromMeta(meta));
      } on Object {
        // Best-effort discard of the open session (offline, quota lapse) —
        // the original failure still surfaces.
        try {
          await handle.abort();
        } on Object {
          // ignored: the commit failure is the informative one
        }
        rethrow;
      }
    } on DriveProviderError catch (error) {
      return DriveResult.failure(_failureFor(error));
    }
  }

  @override
  Future<DriveResult<RemoteDriveItem>> append(
    DriveAppendRequest request,
  ) async {
    final extensionPath = _extensionPath(request.path);
    try {
      final id = await _requireId(extensionPath);
      final meta = await _bridge.appendContent(
        id,
        baseRevision: request.baseRevision,
        base64: base64Encode(request.bytes),
        operationId: request.operationId,
      );
      _cache(_absoluteOf(extensionPath), meta.id);
      return DriveResult.ok(_itemFromMeta(meta));
    } on DriveProviderError catch (error) {
      return DriveResult.failure(_failureFor(error));
    }
  }

  @override
  Future<DriveResult<RemoteDriveItem>> delete(
    DriveDeleteRequest request,
  ) async {
    final extensionPath = _extensionPath(request.path);
    try {
      final id = await _requireId(extensionPath);
      await _bridge.delete(id, baseRevision: request.baseRevision);
      _idByPath.remove(extensionPath);
      // The legacy extension seam acknowledges deletions without a
      // follow-up revision; the authoritative tombstone (with its
      // revision) arrives on the next changes page. The engine only
      // consumes `revision`/`sha256` here — carrying the pre-delete
      // revision keeps the next pull a no-op instead of a phantom
      // re-conflict.
      return DriveResult.ok(
        RemoteDriveItem(
          path: request.path,
          revision: request.baseRevision,
          sha256: null,
          size: 0,
          modifiedAt: DateTime.utc(1970), // tombstone: no live mtime
          deleted: true,
        ),
      );
    } on DriveProviderError catch (error) {
      return DriveResult.failure(_failureFor(error));
    }
  }

  @override
  Future<DriveResult<DriveChangesPage>> changes(
    DriveChangesRequest request,
  ) async {
    try {
      if (_supportsChanges) {
        final batch = await _bridge.changes(request.cursor ?? '');
        final items = <RemoteDriveItem>[];
        for (final entry in batch.entries) {
          if (!_validId(entry.header.id)) {
            // Thread PRRT_…38zE: a malformed id never becomes an
            // authenticated call — skip the row item-wise.
            continue;
          }
          try {
            final item = _itemFromMeta(
              entry.header,
              deleted: entry.op == DriveChangeOp.delete,
            );
            _cache(item.path, entry.header.id);
            items.add(item);
          } on FormatException {
            // DrivePath's portable-name rules keep hostile extension paths
            // local-only: skip the row item-wise.
            continue;
          }
        }
        return DriveResult.ok(
          DriveChangesPage(
            items: items,
            nextCursor: batch.nextCursor,
            hasMore: batch.nextCursor != null,
          ),
        );
      }
      // Full-listing fallback until ain #217 ships `changes` (E4 cap).
      final page = await _bridge.list(
        '/',
        recursive: true,
        limit: fallbackChangesCap,
      );
      if (page.items.length >= fallbackChangesCap) {
        return const DriveResult.failure(
          DriveProviderException(
            DriveErrorKind.transient,
            'cursor required: drive listing exceeded the fallback cap; '
            'retry after the extension ships the changes method (ain #217)',
          ),
        );
      }
      // Full-listing fallback until ain #217 ships `changes` (E4 cap). A
      // live listing carries no tombstones — the page is marked as a full
      // listing so the engine sweeps rows absent from it through the same
      // deleted fence as feed items (thread PRRT_…6NPw).
      return DriveResult.ok(
        DriveChangesPage(items: _itemsFromMetas(page.items), fullListing: true),
      );
    } on DriveProviderError catch (error) {
      return DriveResult.failure(_failureFor(error));
    }
  }

  // ── mapping helpers ──

  /// `/drive/sessions/a.md` → `/sessions/a.md` (the extension namespace:
  /// absolute POSIX, the `/drive` mount prefix stripped; the drive root
  /// maps to `/`).
  String _extensionPath(DrivePath path) {
    final absolute = path.absolute;
    if (absolute == driveRoot) return '/';
    if (absolute.startsWith('$driveRoot/')) {
      return absolute.substring(driveRoot.length);
    }
    throw DriveProviderException(
      DriveErrorKind.invalidResponse,
      'drive path outside the $driveRoot namespace: $absolute',
    );
  }

  DrivePath _absoluteOf(String extensionPath) => extensionPath == '/'
      ? DrivePath.parse(driveRoot)
      : DrivePath.parse('$driveRoot$extensionPath');

  /// Thread PRRT_…38zE: the remote id is attacker-controlled under the GOAL
  /// threat model; anything outside this shape never reaches an extension
  /// call that interpolates it.
  static bool _validId(String id) =>
      RegExp(r'^[A-Za-z0-9._-]{1,128}$').hasMatch(id);

  RemoteDriveItem _itemFromMeta(DriveItemMeta meta, {bool deleted = false}) {
    if (!_validId(meta.id)) {
      throw DriveProviderException(
        DriveErrorKind.invalidResponse,
        'provider returned a malformed item id',
      );
    }
    return RemoteDriveItem(
      path: _absoluteOf(meta.path),
      revision: meta.revision,
      sha256: meta.sha256,
      size: meta.size,
      modifiedAt: meta.modifiedAt ?? DateTime.utc(1970),
      isDirectory: meta.isFolder,
      deleted: deleted,
    );
  }

  /// Item-wise skip of malformed rows (one broken item must not kill the
  /// page); valid rows also feed the path→id cache. gh-2631 R5.3: directory
  /// rows are KEPT — the engine records them as directory placeholders so
  /// the Files listing can present the remote folder namespace.
  List<RemoteDriveItem> _itemsFromMetas(List<DriveItemMeta> metas) {
    final items = <RemoteDriveItem>[];
    for (final meta in metas) {
      if (!_validId(meta.id)) continue;
      try {
        final item = _itemFromMeta(meta);
        _cache(item.path, meta.id);
        items.add(item);
      } on FormatException {
        // DrivePath's portable-name rules keep hostile paths local-only.
        continue;
      }
    }
    return items;
  }

  void _cache(DrivePath path, String id) {
    if (!_validId(id)) return;
    _idByPath[_extensionPath(path)] = id;
  }

  Future<String> _requireId(String extensionPath) async {
    final cached = _idByPath[extensionPath];
    if (cached != null && _validId(cached)) return cached;
    // Resolve through the parent listing (name match) — the seam's only
    // generic path→id discovery.
    final slash = extensionPath.lastIndexOf('/');
    final parent = slash <= 0 ? '/' : extensionPath.substring(0, slash);
    final name = slash <= 0
        ? extensionPath.substring(1)
        : extensionPath.substring(slash + 1);
    final items = await listDrivePages(
      (offset, pageSize) => _bridge.list(
        parent,
        recursive: false,
        limit: pageSize,
        offset: offset,
      ),
      pageSize: _listPageSize,
      maxPages: _maxListPages,
      requireHasMore: true,
    );
    // Resolve every sibling from this walk so boot does not repeat the same
    // paginated listing for each missing session. Item-wise validation and
    // the exact path/name fallback below remain unchanged.
    _itemsFromMetas(items);
    for (final meta in items) {
      if (meta.isFolder) continue;
      if (!_validId(meta.id)) continue;
      if (meta.path == extensionPath || meta.name == name) {
        _idByPath[extensionPath] = meta.id;
        return meta.id;
      }
    }
    throw DriveNotFoundError(extensionPath, 'no drive item for path');
  }

  /// Extension error type → sync-seam kind (the CRAP-descent table
  /// pattern); anything unmapped degrades to transient so a later
  /// flush/hydrate retries it.
  static const _errorKinds = <Type, DriveErrorKind>{
    DriveConflictError: DriveErrorKind.preconditionFailed,
    DriveNotFoundError: DriveErrorKind.notFound,
    DriveInvalidResponseError: DriveErrorKind.invalidResponse,
    DriveQuotaExceededError: DriveErrorKind.quotaExceeded,
    DriveUnauthenticatedError: DriveErrorKind.providerReauthRequired,
    DriveGraceReadonlyError: DriveErrorKind.featureDenied,
    DriveStaleCursorError: DriveErrorKind.transient,
    DriveTooLargeError: DriveErrorKind.tooLarge,
    DriveTransientError: DriveErrorKind.transient,
  };

  DriveProviderException _failureFor(DriveProviderError error) =>
      DriveProviderException(
        _errorKinds[error.runtimeType] ?? DriveErrorKind.transient,
        error.message,
      );
}
