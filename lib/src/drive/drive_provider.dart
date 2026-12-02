import 'dart:async';

/// The product-agnostic remote drive seam (gh-2573).
///
/// The harness owns the interface, the config-driven HTTP backend type and
/// the UI slots; host products supply implementations through pure
/// `product.json` configuration (`drive:` block) against the documented
/// endpoint contract — zero Dart code per product. Custom Dart provider
/// implementations stay OUT of the harness: a host needing code forks the
/// harness.
///
/// Auth reuses the app's existing first-party session token (the same token
/// platform/chat calls carry) via the injected token provider — no new
/// credential flows.
///
/// Error taxonomy is typed, never stringly: callers branch on the sealed
/// [DriveProviderError] subtypes to drive truthful UI states (conflict keeps
/// BOTH versions, quota shows used/limit, unauthenticated prompts re-login,
/// offline/unreachable renders offline state with retry).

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

/// The generic remote drive seam. Implementations ship IN the harness only
/// for config-declared backends ([HttpRemoteDriveProvider]); hosts never
/// write Dart.
abstract interface class RemoteDriveProvider {
  String get providerId;

  /// Lists [folderPath] (`/` = root). Pagination is FIXED by the harness:
  /// `limit` + [offset] (one way — no cursor dialects).
  Future<DriveListResult> list(
    String folderPath, {
    bool recursive = false,
    int? limit,
    int offset = 0,
  });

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
    final segments = path == '/'
        ? <String>[]
        : path.substring(1).split('/');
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
