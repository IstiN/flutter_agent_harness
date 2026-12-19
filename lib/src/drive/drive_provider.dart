import 'dart:async';

/// The product-agnostic remote drive seam (gh-2573, v4).
///
/// The harness owns the INTERFACE, the local-first engine, the UI slots and
/// the JSR provider bridge — NOT any backend wire contract. Providers are
/// JSR extensions: a host's connector registers itself through
/// `jsr.ext.drives.registerProvider` (see `JsrDriveBridge`), `product.json →
/// drive:` carries only `{ provider: "jsr", extensionId, cacheBudgetBytes }`
/// and every provider-specific endpoint, URL or payload contract lives
/// INSIDE the extension, never in the harness.
///
/// Credentials flow through [ConnectionCredentials]: a provider sees only
/// the token of the connection it serves — never other connections'
/// tokens and never the session store itself.
///
/// Error taxonomy is typed, never stringly: callers branch on the sealed
/// [DriveProviderError] subtypes to drive truthful UI states (conflict keeps
/// BOTH versions, quota shows used/limit, unauthenticated prompts re-login,
/// offline/unreachable renders offline state with retry).

/// Per-connection credential source (v4 BR4). A provider receives ONLY
/// the token of the connection it serves — resolved by the host (the JSR
/// bridge grants `capabilities.credentials = ["connection"]` scopes per
/// extension), never the session store itself.
typedef ConnectionCredentials = Future<String?> Function();

/// What a provider can do (v4 capability flags). The engine branches on
/// these instead of probing: `changes(cursor)` delta sync only when
/// [supportsChanges], versions/rename UI affordances only when the
/// matching flag is set, and the upload flow follows [uploadStyle].
final class DriveProviderCapabilities {
  const DriveProviderCapabilities({
    this.supportsChanges = false,
    this.supportsVersions = false,
    this.supportsRename = false,
    this.uploadStyle = DriveUploadStyle.serverRelay,
  });

  /// The provider implements `changes(cursor)` delta sync; false = the
  /// engine full re-lists (paginated) on every sync.
  final bool supportsChanges;

  /// The provider exposes historical revisions (`versions`).
  final bool supportsVersions;

  /// The provider supports renames/moves (`rename`).
  final bool supportsRename;

  /// How bytes cross on upload.
  final DriveUploadStyle uploadStyle;

  /// A JSON-ish map form for bridge descriptors (`{"changes": true, …}`).
  static DriveProviderCapabilities fromDescriptor(Object? node) {
    final map = node is Map ? node.cast<Object?, Object?>() : null;
    return DriveProviderCapabilities(
      supportsChanges: map?['changes'] == true,
      supportsVersions: map?['versions'] == true,
      supportsRename: map?['rename'] == true,
      uploadStyle: map?['uploadStyle'] == 'urlThenPut'
          ? DriveUploadStyle.urlThenPut
          : map?['uploadStyle'] == 'resumable'
          ? DriveUploadStyle.resumable
          : DriveUploadStyle.serverRelay,
    );
  }
}

/// How upload bytes cross to the provider (v4 `uploadStyle` flag).
enum DriveUploadStyle {
  /// Host relays the body server-side (the harness streams through the
  /// opened upload session).
  serverRelay,

  /// Resumable chunked session.
  resumable,

  /// Provider returns a URL; the client PUTs bytes there directly.
  urlThenPut,
}

/// One delta-sync change from [RemoteDriveProvider.changes].
final class DriveChangeEntry {
  const DriveChangeEntry({required this.op, required this.header});

  final DriveChangeOp op;

  /// The current item header. For [DriveChangeOp.delete] only `id` and
  /// `path` are meaningful; other fields may be defaults.
  final DriveItemMeta header;
}

/// The delta-sync operation kind.
enum DriveChangeOp { upsert, delete }

/// One page of [RemoteDriveProvider.changes]: apply the entries in order,
/// then continue from [nextCursor] while [hasMore]. An opaque cursor that
/// the provider no longer accepts surfaces as [DriveStaleCursorError] —
/// the engine drops it and full re-lists (never silently skips changes).
final class DriveChangeBatch {
  const DriveChangeBatch({
    required this.entries,
    this.nextCursor,
    this.hasMore = false,
  });

  final List<DriveChangeEntry> entries;

  /// Pass to the next `changes()` call; null when the provider has no
  /// newer cursor yet.
  final String? nextCursor;
  final bool hasMore;
}

/// One file/folder entry as the backend reports it.
final class DriveItemMeta {
  const DriveItemMeta({
    required this.id,
    required this.path,
    required this.name,
    required this.isFolder,
    required this.size,
    required this.revision,
    this.sha256,
    this.modifiedAt,
  });

  final String id;

  /// Absolute POSIX path from the drive root (`/docs/report.txt`); folders
  /// end without a trailing slash.
  final String path;
  final String name;
  final bool isFolder;
  final int size;

  /// Opaque server revision — the conditional-write base for uploads,
  /// renames and deletes.
  final String revision;
  final String? sha256;
  final DateTime? modifiedAt;

  DriveItemMeta withName(String newName) => DriveItemMeta(
    id: id,
    path: _repath(path, newName),
    name: newName,
    isFolder: isFolder,
    size: size,
    revision: revision,
    sha256: sha256,
    modifiedAt: modifiedAt,
  );

  static String _repath(String path, String newName) {
    final slash = path.lastIndexOf('/');
    return slash <= 0 ? '/$newName' : '${path.substring(0, slash)}/$newName';
  }

  /// Persistence encoding ([LocalDriveStore] tree plane). Modified instants
  /// travel as ISO-8601; absent optionals are omitted from the map.
  Map<String, Object?> toJson() => {
    'id': id,
    'path': path,
    'name': name,
    'isFolder': isFolder,
    'size': size,
    'revision': revision,
    'sha256': ?sha256,
    'modifiedAt': ?modifiedAt?.toIso8601String(),
  };

  /// Inverse of [toJson]; a malformed instant reads back as null (the
  /// header survives, the timestamp is best-effort).
  static DriveItemMeta fromJson(Map<String, Object?> json) => DriveItemMeta(
    id: json['id']! as String,
    path: json['path']! as String,
    name: json['name']! as String,
    isFolder: json['isFolder']! as bool,
    size: json['size']! as int,
    revision: json['revision']! as String,
    sha256: json['sha256'] as String?,
    modifiedAt: json['modifiedAt'] is String
        ? DateTime.tryParse(json['modifiedAt'] as String)
        : null,
  );
}

/// One page of [RemoteDriveProvider.list].
final class DriveListResult {
  const DriveListResult({
    required this.items,
    this.hasMore = false,
    this.total,
  });

  final List<DriveItemMeta> items;
  final bool hasMore;
  final int? total;
}

typedef DrivePageLoader =
    Future<DriveListResult> Function(int offset, int pageSize);

/// Walks offset-paged drive listings with a hard 200-page stop. A short page
/// always ends the walk; [requireHasMore] also honours an explicit backend
/// flag (useful for lease lookups, where a full page may still be the last).
Future<List<DriveItemMeta>> listDrivePages(
  DrivePageLoader loadPage, {
  int pageSize = 100,
  int maxPages = 200,
  bool requireHasMore = false,
}) async {
  final items = <DriveItemMeta>[];
  var offset = 0;
  for (var page = 0; page < maxPages; page++) {
    final result = await loadPage(offset, pageSize);
    items.addAll(result.items);
    if (result.items.length < pageSize ||
        (requireHasMore && !result.hasMore) ||
        result.items.isEmpty) {
      break;
    }
    offset += result.items.length;
  }
  return items;
}

/// Storage quota as the backend reports it (`402`-style payload).
final class DriveQuota {
  const DriveQuota({required this.used, required this.limit});

  final int used;
  final int limit;

  double get usageFraction => limit <= 0 ? 0 : (used / limit).clamp(0.0, 1.0);
}

/// One historical revision of a file ([RemoteDriveProvider.versions]).
final class DriveItemVersion {
  const DriveItemVersion({
    required this.revision,
    required this.size,
    required this.modifiedAt,
    this.sha256,
    this.label,
  });

  final String revision;
  final int size;
  final DateTime modifiedAt;
  final String? sha256;

  /// Backend-provided human label (e.g. a conflict-copy suffix); never
  /// synthesized by the harness.
  final String? label;
}

/// The intent [RemoteDriveProvider.openUpload] receives. Bytes stream
/// through the returned handle; the SERVER verifies [sha256].
final class DriveUploadIntent {
  DriveUploadIntent({
    required this.path,
    required this.size,
    required this.sha256,
    required this.operationId,
    this.baseRevision,
  }) {
    if (size < 0) throw ArgumentError.value(size, 'size');
    DrivePaths.validate(path);
    if (sha256.isEmpty || RegExp(r'[^0-9a-fA-F]').hasMatch(sha256)) {
      throw ArgumentError.value(sha256, 'sha256', 'must be a hex digest');
    }
    if (!RegExp(r'^[A-Za-z0-9._:-]{8,128}$').hasMatch(operationId)) {
      throw ArgumentError.value(
        operationId,
        'operationId',
        'must be a stable idempotency key',
      );
    }
  }

  /// Absolute POSIX target path (`/docs/report.txt`).
  final String path;
  final int size;
  final String sha256;

  /// Conditional write base: stale revisions surface [DriveConflictError]
  /// — never silent last-write-wins.
  final String? baseRevision;

  /// Stable idempotency key: duplicate replay (flaky transport, offline
  /// outbox flush, restart) never duplicates bytes.
  final String operationId;
}

/// One open upload. The body streams to the backend URL (server-relay v1 —
/// no presigned/multipart); a 409/402/413 mid-stream surfaces as the typed
/// error and the session must be treated as discarded.
abstract interface class DriveUploadHandle {
  /// Streams [body]; completes with the committed item meta (the server
  /// verified the sha256). A quota lapse mid-upload throws
  /// [DriveQuotaExceededError] — the backend removes the streamed blob and
  /// the UI must show the quota state, never "saved to cloud".
  Future<DriveItemMeta> upload(Stream<List<int>> body);

  /// Best-effort discard of an open session (offline, user cancel).
  Future<void> abort();
}

/// The generic remote drive seam. The harness ships NO product-facing
/// implementation in `lib/`: providers are JSR extensions registered
/// through the [JsrDriveBridge] (`jsr.ext.drives.registerProvider`) — the
/// adapter there turns a validated registration into this interface.
/// Test/reference implementations live in the reference example-drive
/// extension and the test tree only.
abstract interface class RemoteDriveProvider {
  String get providerId;

  /// What this provider supports (v4 capability flags). The engine
  /// branches on the flags instead of probing.
  DriveProviderCapabilities get capabilities;

  /// Lists [folderPath] (`/` = root). Pagination is FIXED by the harness:
  /// `limit` + [offset] (one way — no cursor dialects); the engine pages
  /// until `hasMore` is false, so no page cap can truncate the tree.
  Future<DriveListResult> list(
    String folderPath, {
    bool recursive = false,
    int? limit,
    int offset = 0,
  });

  /// Delta sync (v4 MetadataSync): the entries that changed since
  /// [cursor], in order. Only meaningful when
  /// [DriveProviderCapabilities.supportsChanges]. A cursor the provider
  /// no longer accepts throws [DriveStaleCursorError] — the caller drops
  /// the stored cursor and full re-lists.
  Future<DriveChangeBatch> changes(String cursor);

  /// Opens a server-relay upload for [intent]; stream the body through the
  /// returned handle.
  Future<DriveUploadHandle> openUpload(DriveUploadIntent intent);

  /// Streams the file content; [revision] pins a historical version.
  Stream<List<int>> download(String id, {String? revision});

  Future<DriveItemMeta> meta(String id);

  Future<List<DriveItemVersion>> versions(String id);

  /// Moves/renames to [newPath] (absolute). [ifMatch] is the caller's
  /// known base revision; a stale one throws [DriveConflictError].
  Future<DriveItemMeta> rename(String id, String newPath, {String? ifMatch});

  /// Deletes the item. A stale [baseRevision] throws [DriveConflictError].
  Future<void> delete(String id, {String? baseRevision});

  Future<DriveQuota> quota();
}

/// Typed provider errors (sealed — UI branches exhaustively).
sealed class DriveProviderError implements Exception {
  const DriveProviderError(this.message);

  final String message;

  @override
  String toString() => '$runtimeType($message)';
}

/// Stale base revision (HTTP 409). The UI keeps BOTH versions — a conflict
/// copy with a suffix — never silent last-write-wins.
final class DriveConflictError extends DriveProviderError {
  const DriveConflictError(this.currentRevision, [super.message = 'conflict']);

  /// The backend's current revision; retry with it as the new base after
  /// the user chose a resolution.
  final String currentRevision;
}

/// Storage quota exhausted (HTTP 402).
final class DriveQuotaExceededError extends DriveProviderError {
  const DriveQuotaExceededError(
    this.used,
    this.limit, [
    super.message = 'quota exceeded',
  ]) : assert(used >= 0),
       assert(limit >= 0);

  final int used;
  final int limit;
}

/// Billing grace period: reads keep working, writes are read-only. The UI
/// surfaces the plan state instead of failing the whole panel.
final class DriveGraceReadonlyError extends DriveProviderError {
  const DriveGraceReadonlyError([super.message = 'grace period read-only']);
}

final class DriveNotFoundError extends DriveProviderError {
  const DriveNotFoundError(this.id, [super.message = 'not found']);

  final String id;
}

/// Session token expired/invalid — surface re-login, never silent data
/// loss (the local cache and outbox stay untouched).
final class DriveUnauthenticatedError extends DriveProviderError {
  const DriveUnauthenticatedError([super.message = 'unauthenticated']);
}

/// File exceeds the backend per-file cap (HTTP 413) — honest "file too
/// large" UI.
final class DriveTooLargeError extends DriveProviderError {
  const DriveTooLargeError([this.maxBytes, super.message = 'file too large']);

  final int? maxBytes;
}

/// Backend unreachable / 5xx / timeout — the offline-state UI with a retry
/// affordance, never a crash.
final class DriveTransientError extends DriveProviderError {
  const DriveTransientError([
    this.statusCode,
    super.message = 'provider unreachable',
  ]);

  final int? statusCode;
}

final class DriveInvalidResponseError extends DriveProviderError {
  const DriveInvalidResponseError(super.message);
}

/// The stored delta-sync cursor is no longer valid (server-side expiry or
/// retention trim). The engine answers it with a paginated full re-list —
/// never silent change loss. This is a sync-protocol signal, not a UI
/// error state.
final class DriveStaleCursorError extends DriveProviderError {
  const DriveStaleCursorError([super.message = 'stale changes cursor']);
}

/// Harness-side path validation mirroring the backend limits (E1): long
/// paths / deep folders fail fast with a typed error instead of a round
/// trip.
abstract final class DrivePaths {
  /// Backend-aligned limits (documented in docs/product-cloud.md).
  static const maxSegmentBytes = 255;
  static const maxTotalBytes = 4096;
  static const maxDepth = 64;

  /// Validates an absolute POSIX drive path.
  static void validate(String path) {
    _validateShape(path);
    _validateSegments(path);
  }

  /// Whole-path checks: absolute POSIX, no separators/control characters,
  /// byte budget, no trailing slash. (Kept small — the CRAP ratchet pins
  /// every function under the 12.0 line, gh-2573 rework.)
  static void _validateShape(String path) {
    if (path.isEmpty || !path.startsWith('/')) {
      throw ArgumentError.value(path, 'path', 'must be absolute POSIX');
    }
    if (path.contains('\\') || RegExp(r'[\x00-\x1f\x7f]').hasMatch(path)) {
      throw ArgumentError.value(path, 'path', 'control/separator character');
    }
    if (utf8Length(path) > maxTotalBytes) {
      throw ArgumentError('path exceeds $maxTotalBytes bytes');
    }
    if (path.length > 1 && path.endsWith('/')) {
      throw ArgumentError.value(path, 'path', 'trailing slash');
    }
  }

  /// Per-segment checks: depth ceiling, no empty/dotted segments, segment
  /// byte budget.
  static void _validateSegments(String path) {
    final segments = path == '/' ? <String>[] : path.substring(1).split('/');
    if (path != '/' && segments.length > maxDepth) {
      throw ArgumentError('path exceeds $maxDepth segments');
    }
    for (final segment in segments) {
      if (segment.isEmpty || segment == '.' || segment == '..') {
        throw ArgumentError.value(path, 'path', 'empty/dotted segment');
      }
      if (utf8Length(segment) > maxSegmentBytes) {
        throw ArgumentError('segment exceeds $maxSegmentBytes bytes');
      }
    }
  }

  /// Joins [parent] and [childName] with validation.
  static String join(String parent, String childName) {
    final joined = parent == '/' ? '/$childName' : '$parent/$childName';
    validate(joined);
    return joined;
  }

  static int utf8Length(String value) {
    var length = 0;
    for (final codeUnit in value.codeUnits) {
      length += codeUnit < 0x80
          ? 1
          : codeUnit < 0x800
          ? 2
          : 3;
    }
    return length;
  }
}
