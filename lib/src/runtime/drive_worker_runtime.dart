/// Shared background runtime for Drive sync (Phase 2).
///
/// Pure Dart: no Flutter imports. The same class runs inline, inside a
/// native isolate and inside a Dart-compiled Web Worker. It owns a
/// [DriveSyncEngine] and translates protocol requests into engine calls.
/// Host-bound dependencies (the Drive provider backed by the JS extension,
/// sandbox files while the host owns them) are reached through host calls.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../cloud/drive_contract.dart';
import '../cloud/drive_sync_engine.dart';
import '../cloud/drive_sync_store.dart';
import '../env/execution_env.dart';

import '../product/fa_product_config.dart' show CloudIdentity;
import 'runtime_protocol.dart';

/// Sends a host call and waits for its result.
typedef RuntimeHostCallSender =
    Future<RuntimeHostResult> Function(RuntimeHostCall call);

/// Emits a runtime event to the host.
typedef RuntimeEventEmitter = void Function(RuntimeEvent event);

// ── codecs ─────────────────────────────────────────────────────────────

Map<String, Object?> encodeDriveSnapshot(DriveWorkspaceSnapshot snapshot) => {
  'storageRevision': snapshot.storageRevision,
  // Pending operation bytes stay in the worker/IndexedDB. The host only
  // needs paths, status and counts; shipping and re-hashing those payloads
  // on every snapshot RPC was the idle main-thread SHA-256 loop.
  'payload': snapshot.payloadJson(includePendingBytes: false),
};

DriveWorkspaceSnapshot decodeDriveSnapshot(Map<String, Object?> map) =>
    DriveWorkspaceSnapshot.fromPayload(
      (map['payload']! as Map).cast<String, Object?>(),
      storageRevision: (map['storageRevision']! as num).toInt(),
    );

Map<String, Object?> encodeScope(DriveMountScope scope) => {
  'providerId': scope.providerId,
  'connectionId': scope.connectionId,
  'tenantId': scope.tenantId,
  'subject': scope.subject,
  'mount': scope.mount,
};

DriveMountScope decodeScope(Object? raw) {
  final map = (raw! as Map).cast<String, Object?>();
  return DriveMountScope(
    providerId: map['providerId']! as String,
    connectionId: map['connectionId']! as String,
    tenantId: map['tenantId']! as String,
    subject: map['subject']! as String,
    mount: map['mount']! as String,
  );
}

Map<String, Object?> encodeIdentity(CloudIdentity identity) => {
  'tenantId': identity.tenantId,
  'subject': identity.subject,
  'deviceId': identity.deviceId,
  'authGeneration': identity.authGeneration,
};

CloudIdentity decodeIdentity(Object? raw) {
  final map = (raw! as Map).cast<String, Object?>();
  return CloudIdentity(
    tenantId: map['tenantId']! as String,
    subject: map['subject']! as String,
    deviceId: map['deviceId']! as String,
    authGeneration: (map['authGeneration']! as num).toInt(),
  );
}

String encodeBytes(Uint8List bytes) => base64Encode(bytes);

Uint8List decodeBytes(Object? value) {
  if (value is Uint8List) return value;
  if (value is List<int>) return Uint8List.fromList(value);
  if (value is String) return Uint8List.fromList(base64Decode(value));
  throw const FormatException('expected bytes');
}

Map<String, Object?> encodeItem(RemoteDriveItem item) => {
  'path': item.path.absolute,
  'revision': item.revision,
  'sha256': item.sha256,
  'size': item.size,
  'modifiedAt': item.modifiedAt.toUtc().toIso8601String(),
  'isDirectory': item.isDirectory,
  'deleted': item.deleted,
  'etag': item.etag,
  'mime': item.mime,
};

RemoteDriveItem decodeItem(Object? raw) {
  final map = (raw! as Map).cast<String, Object?>();
  return RemoteDriveItem(
    path: DrivePath.parse(map['path']! as String),
    revision: map['revision'] as String?,
    sha256: map['sha256'] as String?,
    size: (map['size']! as num).toInt(),
    modifiedAt: DateTime.parse(map['modifiedAt']! as String).toUtc(),
    isDirectory: map['isDirectory'] == true,
    deleted: map['deleted'] == true,
    etag: map['etag'] as String?,
    mime: map['mime'] as String?,
  );
}

Map<String, Object?> encodeCapabilities(DriveCapabilities c) => {
  'deltaCursors': c.deltaCursors,
  'conditionalWrites': c.conditionalWrites,
  'revisions': c.revisions,
  'hashes': c.hashes,
  'move': c.move,
  'trash': c.trash,
  'maxFileBytes': c.maxFileBytes,
};

DriveCapabilities decodeCapabilities(Object? raw) {
  final m = (raw! as Map).cast<String, Object?>();
  return DriveCapabilities(
    deltaCursors: m['deltaCursors'] == true,
    conditionalWrites: m['conditionalWrites'] == true,
    revisions: m['revisions'] == true,
    hashes: m['hashes'] == true,
    move: m['move'] == true,
    trash: m['trash'] == true,
    maxFileBytes: (m['maxFileBytes']! as num).toInt(),
  );
}

Map<String, Object?> _encodeError(DriveProviderException e) => {
  'kind': e.kind.name,
  'message': e.message,
  if (e.statusCode != null) 'statusCode': e.statusCode,
  if (e.retryAfter != null) 'retryAfterMs': e.retryAfter!.inMilliseconds,
  if (e.providerOperationId != null)
    'providerOperationId': e.providerOperationId,
};

DriveProviderException _decodeError(Map<String, Object?> e) =>
    DriveProviderException(
      DriveErrorKind.values.firstWhere(
        (kind) => kind.name == e['kind'],
        orElse: () => DriveErrorKind.transient,
      ),
      e['message'] as String? ?? '',
      statusCode: (e['statusCode'] as num?)?.toInt(),
      retryAfter: e['retryAfterMs'] is num
          ? Duration(milliseconds: (e['retryAfterMs']! as num).toInt())
          : null,
      providerOperationId: e['providerOperationId'] as String?,
    );

Map<String, Object?> _encodeResult<T>(
  DriveResult<T> result,
  Object? Function(T value) encode,
) => result.isOk
    ? {'value': encode(result.value as T)}
    : {'error': _encodeError(result.error!)};

DriveResult<T> _decodeResult<T>(
  Map<String, Object?> map,
  T Function(Object? value) decode,
) {
  final error = map['error'];
  if (error is Map) {
    return DriveResult.failure(_decodeError(error.cast<String, Object?>()));
  }
  return DriveResult.ok(decode(map['value']));
}

// ── host side: serve provider and file calls ───────────────────────────

/// Host handler for [RuntimeHostService.driveProvider] calls: runs them on
/// the real provider (the JS extension bridge lives on the main side).
final class DriveProviderHostHandler {
  DriveProviderHostHandler(this.provider);

  final DriveSyncProvider provider;

  Future<RuntimeHostResult> handle(RuntimeHostCall call) async {
    final a = call.args;
    try {
      switch (call.method) {
        case 'describe':
          return RuntimeHostResult.ok(
            id: call.id,
            result: {
              'providerId': provider.providerId,
              'capabilities': encodeCapabilities(provider.capabilities),
              'supportsAppend': provider is DriveAppendProvider,
            },
          );
        case 'list':
          final r = await provider.list(
            DriveListRequest(
              scope: decodeScope(a['scope']),
              path: DrivePath.parse(a['path']! as String),
              cursor: a['cursor'] as String?,
            ),
          );
          return RuntimeHostResult.ok(
            id: call.id,
            result: _encodeResult(
              r,
              (items) => [for (final item in items) encodeItem(item)],
            ),
          );
        case 'get':
          final r = await provider.get(
            decodeScope(a['scope']),
            DrivePath.parse(a['path']! as String),
          );
          return RuntimeHostResult.ok(
            id: call.id,
            result: _encodeResult(r, encodeItem),
          );
        case 'download':
          final r = await provider.download(
            decodeScope(a['scope']),
            DrivePath.parse(a['path']! as String),
          );
          return RuntimeHostResult.ok(
            id: call.id,
            result: _encodeResult(
              r,
              (d) => {
                'item': encodeItem(d.item),
                'bytes': encodeBytes(d.bytes),
              },
            ),
          );
        case 'upload':
          final r = await provider.upload(
            DriveUploadRequest(
              scope: decodeScope(a['scope']),
              path: DrivePath.parse(a['path']! as String),
              bytes: decodeBytes(a['bytes']),
              operationId: a['operationId']! as String,
              baseRevision: a['baseRevision'] as String?,
              contentType:
                  a['contentType'] as String? ?? 'application/octet-stream',
              authGeneration: (a['authGeneration'] as num?)?.toInt() ?? 1,
              sha256: a['sha256'] as String?,
            ),
          );
          return RuntimeHostResult.ok(
            id: call.id,
            result: _encodeResult(r, encodeItem),
          );
        case 'delete':
          final r = await provider.delete(
            DriveDeleteRequest(
              scope: decodeScope(a['scope']),
              path: DrivePath.parse(a['path']! as String),
              operationId: a['operationId']! as String,
              baseRevision: a['baseRevision'] as String?,
              authGeneration: (a['authGeneration'] as num?)?.toInt() ?? 1,
            ),
          );
          return RuntimeHostResult.ok(
            id: call.id,
            result: _encodeResult(r, encodeItem),
          );
        case 'changes':
          final r = await provider.changes(
            DriveChangesRequest(
              scope: decodeScope(a['scope']),
              cursor: a['cursor'] as String?,
            ),
          );
          return RuntimeHostResult.ok(
            id: call.id,
            result: _encodeResult(
              r,
              (page) => {
                'items': [for (final item in page.items) encodeItem(item)],
                'nextCursor': page.nextCursor,
                'hasMore': page.hasMore,
                'fullListing': page.fullListing,
              },
            ),
          );
        case 'append':
          final DriveSyncProvider appendProvider = provider;
          if (appendProvider is! DriveAppendProvider) {
            return RuntimeHostResult.failure(
              id: call.id,
              error: const RuntimeError(
                code: 'unsupported',
                message: 'provider does not support append',
              ),
            );
          }
          final r = await (appendProvider as DriveAppendProvider).append(
            DriveAppendRequest(
              scope: decodeScope(a['scope']),
              path: DrivePath.parse(a['path']! as String),
              bytes: decodeBytes(a['bytes']),
              baseRevision: (a['baseRevision']! as num).toInt(),
              operationId: a['operationId'] as String?,
              authGeneration: (a['authGeneration'] as num?)?.toInt() ?? 1,
            ),
          );
          return RuntimeHostResult.ok(
            id: call.id,
            result: _encodeResult(r, encodeItem),
          );
      }
      return RuntimeHostResult.failure(
        id: call.id,
        error: RuntimeError(
          code: 'unsupported',
          message: 'unknown provider method ${call.method}',
        ),
      );
    } on DriveProviderException catch (e) {
      return RuntimeHostResult.ok(
        id: call.id,
        result: {'error': _encodeError(e)},
      );
    }
  }
}

/// Host handler for [RuntimeHostService.fileEnv] calls on the host-owned
/// sandbox env (web Phase 2: the main tab owns the in-memory files).
final class FileEnvHostHandler {
  FileEnvHostHandler(this.env);

  final ExecutionEnv env;

  static Map<String, Object?> _wrapFileResult<T>(
    Result<T, FileError> r,
    Object? Function(T) f,
  ) {
    if (r.isOk) return {'ok': f(r.valueOrNull as T)};
    final e = r.errorOrNull!;
    return {
      'error': {'code': e.code.name, 'message': e.message},
    };
  }

  late final Map<
    String,
    Future<RuntimeHostResult> Function(RuntimeHostCall call, String path)
  >
  _fileHandlers = {
    'readBinaryFile': _fileReadBinaryFile,
    'writeBinaryFile': _fileWriteBinaryFile,
    'exists': _fileExists,
    'remove': _fileRemove,
    'createDir': _fileCreateDir,
    'fileInfo': _fileFileInfo,
    'listDir': _fileListDir,
    'appendFile': _fileAppendFile,
    'exec': _fileExec,
  };

  Future<RuntimeHostResult> handle(RuntimeHostCall call) async {
    final path = call.args['path'] as String? ?? '';
    final handler = _fileHandlers[call.method];
    if (handler == null) {
      return RuntimeHostResult.failure(
        id: call.id,
        error: RuntimeError(
          code: 'unsupported',
          message: 'unknown file method ${call.method}',
        ),
      );
    }
    return handler(call, path);
  }

  Future<RuntimeHostResult> _fileReadBinaryFile(
    RuntimeHostCall call,
    String path,
  ) async {
    final r = await env.readBinaryFile(path);
    return RuntimeHostResult.ok(
      id: call.id,
      result: _wrapFileResult(r, (bytes) => encodeBytes(bytes)),
    );
  }

  Future<RuntimeHostResult> _fileWriteBinaryFile(
    RuntimeHostCall call,
    String path,
  ) async {
    final r = await env.writeBinaryFile(path, decodeBytes(call.args['bytes']));
    return RuntimeHostResult.ok(
      id: call.id,
      result: _wrapFileResult(r, (_) => null),
    );
  }

  Future<RuntimeHostResult> _fileExists(
    RuntimeHostCall call,
    String path,
  ) async {
    final r = await env.exists(path);
    return RuntimeHostResult.ok(
      id: call.id,
      result: _wrapFileResult(r, (v) => v),
    );
  }

  Future<RuntimeHostResult> _fileRemove(
    RuntimeHostCall call,
    String path,
  ) async {
    final r = await env.remove(
      path,
      recursive: call.args['recursive'] == true,
      force: call.args['force'] == true,
    );
    return RuntimeHostResult.ok(
      id: call.id,
      result: _wrapFileResult(r, (_) => null),
    );
  }

  Future<RuntimeHostResult> _fileCreateDir(
    RuntimeHostCall call,
    String path,
  ) async {
    final r = await env.createDir(
      path,
      recursive: call.args['recursive'] != false,
    );
    return RuntimeHostResult.ok(
      id: call.id,
      result: _wrapFileResult(r, (_) => null),
    );
  }

  Future<RuntimeHostResult> _fileFileInfo(
    RuntimeHostCall call,
    String path,
  ) async {
    final r = await env.fileInfo(path);
    return RuntimeHostResult.ok(
      id: call.id,
      result: _wrapFileResult(
        r,
        (info) => {
          'name': info.name,
          'path': info.path,
          'kind': info.kind.name,
          'size': info.size,
          'mtimeMs': info.mtimeMs,
        },
      ),
    );
  }

  Future<RuntimeHostResult> _fileListDir(
    RuntimeHostCall call,
    String path,
  ) async {
    final r = await env.listDir(path);
    return RuntimeHostResult.ok(
      id: call.id,
      result: _wrapFileResult(
        r,
        (items) => [
          for (final info in items)
            {
              'name': info.name,
              'path': info.path,
              'kind': info.kind.name,
              'size': info.size,
              'mtimeMs': info.mtimeMs,
            },
        ],
      ),
    );
  }

  Future<RuntimeHostResult> _fileAppendFile(
    RuntimeHostCall call,
    String path,
  ) async {
    final r = await env.appendFile(path, call.args['content'] as String? ?? '');
    return RuntimeHostResult.ok(
      id: call.id,
      result: _wrapFileResult(r, (_) => null),
    );
  }

  Future<RuntimeHostResult> _fileExec(RuntimeHostCall call, String path) async {
    final cmd = call.args['command'] as String? ?? '';
    final timeoutMs = (call.args['timeoutMs'] as num?)?.toInt();
    final r = await env.exec(
      cmd,
      options: timeoutMs != null
          ? ShellExecOptions(timeout: Duration(milliseconds: timeoutMs))
          : null,
    );
    return switch (r) {
      Ok(:final value) => RuntimeHostResult.ok(
        id: call.id,
        result: {
          'ok': {
            'exitCode': value.exitCode,
            'stdout': value.stdout,
            'stderr': value.stderr,
          },
        },
      ),
      Err(:final error) => RuntimeHostResult.ok(
        id: call.id,
        result: {
          'error': {'code': error.code.name, 'message': error.message},
        },
      ),
    };
  }
}

// ── runtime side proxies ───────────────────────────────────────────────

/// [DriveSyncProvider] that forwards every call to the host.
final class RpcDriveSyncProvider
    implements DriveSyncProvider, DriveAppendProvider {
  RpcDriveSyncProvider._(
    this._send,
    this.providerId,
    this.capabilities,
    this._append,
  );

  final RuntimeHostCallSender _send;

  @override
  final String providerId;

  @override
  final DriveCapabilities capabilities;

  final bool _append;

  bool get supportsAppend => _append;

  static Future<RpcDriveSyncProvider> connect(
    RuntimeHostCallSender send,
  ) async {
    final described = await send(
      const RuntimeHostCall(
        id: 0,
        service: RuntimeHostService.driveProvider,
        method: 'describe',
      ),
    );
    if (!described.isOk) {
      throw StateError(
        'drive provider describe failed: ${described.error!.message}',
      );
    }
    return RpcDriveSyncProvider._(
      send,
      described.result['providerId']! as String,
      decodeCapabilities(described.result['capabilities']),
      described.result['supportsAppend'] == true,
    );
  }

  Future<Map<String, Object?>> _call(
    String method,
    Map<String, Object?> args,
  ) async {
    final result = await _send(
      RuntimeHostCall(
        id: 0,
        service: RuntimeHostService.driveProvider,
        method: method,
        args: args,
      ),
    );
    if (!result.isOk) {
      throw _decodeError({
        'kind': result.error!.code,
        'message': result.error!.message,
      });
    }
    return result.result;
  }

  @override
  Future<DriveResult<List<RemoteDriveItem>>> list(DriveListRequest r) async =>
      _decodeResult(
        await _call('list', {
          'scope': encodeScope(r.scope),
          'path': r.path.absolute,
          'cursor': r.cursor,
        }),
        (v) => [for (final item in v! as List) decodeItem(item)],
      );

  @override
  Future<DriveResult<RemoteDriveItem>> get(
    DriveMountScope scope,
    DrivePath path,
  ) async => _decodeResult(
    await _call('get', {'scope': encodeScope(scope), 'path': path.absolute}),
    decodeItem,
  );

  @override
  Future<DriveResult<RemoteDriveDownload>> download(
    DriveMountScope scope,
    DrivePath path,
  ) async => _decodeResult(
    await _call('download', {
      'scope': encodeScope(scope),
      'path': path.absolute,
    }),
    (v) {
      final m = (v! as Map).cast<String, Object?>();
      return RemoteDriveDownload(
        item: decodeItem(m['item']),
        bytes: decodeBytes(m['bytes']),
      );
    },
  );

  @override
  Future<DriveResult<RemoteDriveItem>> upload(DriveUploadRequest r) async =>
      _decodeResult(
        await _call('upload', {
          'scope': encodeScope(r.scope),
          'path': r.path.absolute,
          'bytes': encodeBytes(r.bytes),
          'operationId': r.operationId,
          'baseRevision': r.baseRevision,
          'contentType': r.contentType,
          'authGeneration': r.authGeneration,
          'sha256': r.sha256,
        }),
        decodeItem,
      );

  @override
  Future<DriveResult<RemoteDriveItem>> delete(DriveDeleteRequest r) async =>
      _decodeResult(
        await _call('delete', {
          'scope': encodeScope(r.scope),
          'path': r.path.absolute,
          'operationId': r.operationId,
          'baseRevision': r.baseRevision,
          'authGeneration': r.authGeneration,
        }),
        decodeItem,
      );

  @override
  Future<DriveResult<DriveChangesPage>> changes(DriveChangesRequest r) async =>
      _decodeResult(
        await _call('changes', {
          'scope': encodeScope(r.scope),
          'cursor': r.cursor,
        }),
        (v) {
          final m = (v! as Map).cast<String, Object?>();
          return DriveChangesPage(
            items: [for (final item in m['items']! as List) decodeItem(item)],
            nextCursor: m['nextCursor'] as String?,
            hasMore: m['hasMore'] == true,
            fullListing: m['fullListing'] == true,
          );
        },
      );

  @override
  Future<DriveResult<RemoteDriveItem>> append(DriveAppendRequest r) async {
    if (!_append) {
      return DriveResult.failure(
        const DriveProviderException(
          DriveErrorKind.permanent,
          'provider does not support append',
        ),
      );
    }
    return _decodeResult(
      await _call('append', {
        'scope': encodeScope(r.scope),
        'path': r.path.absolute,
        'bytes': encodeBytes(r.bytes),
        'baseRevision': r.baseRevision,
        'operationId': r.operationId,
        'authGeneration': r.authGeneration,
      }),
      decodeItem,
    );
  }
}

/// Sandbox [ExecutionEnv] whose file operations are served by the host.
/// Used on web while the main tab owns the in-memory sandbox.
final class RpcExecutionEnv implements ExecutionEnv {
  RpcExecutionEnv(this._send, {this.cwd = '/'});

  final RuntimeHostCallSender _send;

  @override
  final String cwd;

  Future<Result<T, FileError>> _call<T>(
    String method,
    Map<String, Object?> args,
    T Function(Object? ok) decode,
  ) async {
    final result = await _send(
      RuntimeHostCall(
        id: 0,
        service: RuntimeHostService.fileEnv,
        method: method,
        args: args,
      ),
    );
    if (!result.isOk) {
      return Err(FileError(FileErrorCode.unknown, result.error!.message));
    }
    final error = result.result['error'];
    if (error is Map) {
      final e = error.cast<String, Object?>();
      return Err(
        FileError(
          FileErrorCode.values.firstWhere(
            (code) => code.name == e['code'],
            orElse: () => FileErrorCode.unknown,
          ),
          e['message'] as String? ?? '',
          path: args['path'] as String?,
        ),
      );
    }
    return Ok(decode(result.result['ok']));
  }

  String _abs(String path) {
    if (path.startsWith('/')) return path;
    if (path == '.' || path.isEmpty) return cwd;
    return cwd.endsWith('/') ? '$cwd$path' : '$cwd/$path';
  }

  @override
  Future<Result<String, FileError>> absolutePath(String path) async =>
      Ok(_abs(path));

  @override
  Future<Result<String, FileError>> joinPath(List<String> parts) async =>
      Ok(parts.join('/').replaceAll(RegExp('/+'), '/'));

  @override
  Future<Result<Uint8List, FileError>> readBinaryFile(String path) =>
      _call('readBinaryFile', {'path': path}, decodeBytes);

  @override
  Future<Result<String, FileError>> readTextFile(String path) async {
    final r = await readBinaryFile(path);
    if (r.isErr) return Err(r.errorOrNull!);
    return Ok(utf8.decode(r.valueOrNull!, allowMalformed: true));
  }

  @override
  Future<Result<List<String>, FileError>> readTextLines(
    String path, {
    int? maxLines,
  }) async {
    final r = await readTextFile(path);
    if (r.isErr) return Err(r.errorOrNull!);
    final lines = const LineSplitter().convert(r.valueOrNull!);
    return Ok(maxLines == null ? lines : lines.take(maxLines).toList());
  }

  @override
  Future<Result<void, FileError>> writeBinaryFile(
    String path,
    Uint8List content,
  ) => _call('writeBinaryFile', {
    'path': path,
    'bytes': encodeBytes(content),
  }, (_) {});

  @override
  Future<Result<void, FileError>> writeFile(String path, String content) =>
      writeBinaryFile(path, Uint8List.fromList(utf8.encode(content)));

  @override
  Future<Result<void, FileError>> appendFile(String path, String content) =>
      _call('appendFile', {'path': path, 'content': content}, (_) {});

  @override
  Future<Result<bool, FileError>> exists(String path) =>
      _call('exists', {'path': path}, (ok) => ok == true);

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) => _call('remove', {
    'path': path,
    'recursive': recursive,
    'force': force,
  }, (_) {});

  @override
  Future<Result<void, FileError>> createDir(
    String path, {
    bool recursive = true,
  }) => _call('createDir', {'path': path, 'recursive': recursive}, (_) {});

  @override
  Future<Result<FileInfo, FileError>> fileInfo(String path) =>
      _call('fileInfo', {'path': path}, (ok) {
        final m = (ok! as Map).cast<String, Object?>();
        return FileInfo(
          name: m['name']! as String,
          path: m['path']! as String,
          kind: FileKind.values.firstWhere(
            (kind) => kind.name == m['kind'],
            orElse: () => FileKind.file,
          ),
          size: (m['size']! as num).toInt(),
          mtimeMs: (m['mtimeMs']! as num).toInt(),
        );
      });

  @override
  Future<Result<List<FileInfo>, FileError>> listDir(String path) =>
      _call('listDir', {'path': path}, (ok) {
        final raw = ok as List? ?? const [];
        return [
          for (final item in raw)
            if (item is Map)
              () {
                final m = item.cast<String, Object?>();
                return FileInfo(
                  name: m['name']! as String,
                  path: m['path']! as String,
                  kind: FileKind.values.firstWhere(
                    (kind) => kind.name == m['kind'],
                    orElse: () => FileKind.file,
                  ),
                  size: (m['size']! as num).toInt(),
                  mtimeMs: (m['mtimeMs']! as num).toInt(),
                );
              }(),
        ];
      });

  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) async {
    final result = await _send(
      RuntimeHostCall(
        id: 0,
        service: RuntimeHostService.fileEnv,
        method: 'exec',
        args: {
          'command': command,
          if (options?.timeout != null)
            'timeoutMs': options!.timeout!.inMilliseconds,
        },
      ),
    );
    if (!result.isOk) {
      return Err(
        ExecutionError(ExecutionErrorCode.unknown, result.error!.message),
      );
    }
    final error = result.result['error'];
    if (error is Map) {
      final e = error.cast<String, Object?>();
      return Err(
        ExecutionError(
          ExecutionErrorCode.values.firstWhere(
            (code) => code.name == e['code'],
            orElse: () => ExecutionErrorCode.unknown,
          ),
          e['message'] as String? ?? '',
        ),
      );
    }
    final ok =
        (result.result['ok'] as Map?)?.cast<String, Object?>() ?? const {};
    return Ok(
      ShellExecResult(
        exitCode: (ok['exitCode'] as num?)?.toInt() ?? 0,
        stdout: ok['stdout'] as String? ?? '',
        stderr: ok['stderr'] as String? ?? '',
      ),
    );
  }
}

/// Runtime request dispatcher: owns the [DriveSyncEngine] and maps
/// `drive.*` requests onto it.
final class DriveWorkerRuntime {
  DriveWorkerRuntime({required this.engine, required this.emit});

  final DriveSyncEngine engine;
  final RuntimeEventEmitter emit;

  bool _listening = false;

  void _ensureListener() {
    if (_listening) return;
    _listening = true;
    engine.addSnapshotListener((scopeKey) {
      emit(
        RuntimeEvent(
          topic: 'drive.snapshotChanged',
          data: {'scopeKey': scopeKey},
        ),
      );
    });
  }

  late final Map<
    String,
    Future<RuntimeResponse> Function(RuntimeRequest request)
  >
  _driveHandlers = {
    'drive.enqueueUpload': _handleEnqueueUpload,
    'drive.enqueueDelete': _handleEnqueueDelete,
    'drive.markTooLarge': _handleMarkTooLarge,
    'drive.refencePending': _handleRefencePending,
    'drive.flush': _handleFlush,
    'drive.pull': _handlePull,
    'drive.hydrate': _handleHydrate,
    'drive.evictToBudget': _handleEvictToBudget,
    'drive.resolveConflictKeepLocal': _handleResolveKeepLocal,
    'drive.resolveConflictAcceptRemote': _handleResolveAcceptRemote,
    'drive.snapshot': _handleSnapshot,
    'drive.noteLocalMutation': _handleNoteLocalMutation,
    'drive.ping': _handlePing,
  };

  Future<RuntimeResponse> handle(RuntimeRequest request) async {
    _ensureListener();
    try {
      // Decode eagerly, before the method lookup, so a malformed scope or
      // identity is rejected the same way for every method.
      _scopeOf(request.params);
      _identityOf(request.params);
      final handler = _driveHandlers[request.method];
      if (handler == null) {
        return RuntimeResponse.failure(
          id: request.id,
          error: RuntimeError(
            code: 'unsupported',
            message: 'unknown runtime method ${request.method}',
          ),
        );
      }
      return await handler(request);
    } on DriveProviderException catch (e) {
      return RuntimeResponse.failure(
        id: request.id,
        error: RuntimeError(
          code: e.kind.name,
          message: e.message,
          details: _encodeError(e),
        ),
      );
    } on DriveStoreConcurrencyException catch (e) {
      return RuntimeResponse.failure(
        id: request.id,
        error: RuntimeError(code: 'storeConcurrency', message: e.scopeKey),
      );
    } on Object catch (e) {
      return RuntimeResponse.failure(
        id: request.id,
        error: RuntimeError(
          code: e is StateError || e is FormatException || e is ArgumentError
              ? 'invalidArgument'
              : 'runtime',
          message: '$e',
          details: {'type': e.runtimeType.toString()},
        ),
      );
    }
  }

  // Scope/identity are decoded per call, as before: a malformed scope on any
  // method (including ping) is still rejected as an invalid argument.
  static DriveMountScope? _scopeOf(Map<String, Object?> p) =>
      p['scope'] == null ? null : decodeScope(p['scope']);

  static CloudIdentity? _identityOf(Map<String, Object?> p) =>
      p['identity'] == null ? null : decodeIdentity(p['identity']);

  static DrivePath _pathOf(Map<String, Object?> p) =>
      DrivePath.parse(p['path']! as String);

  static RuntimeResponse _snapshotResponse(
    RuntimeRequest request,
    DriveWorkspaceSnapshot snapshot,
  ) => RuntimeResponse.ok(
    id: request.id,
    result: {'snapshot': encodeDriveSnapshot(snapshot)},
  );

  Future<RuntimeResponse> _handleEnqueueUpload(RuntimeRequest request) async {
    final p = request.params;
    final snapshot = await engine.enqueueUpload(
      _scopeOf(p)!,
      _identityOf(p)!,
      _pathOf(p),
      decodeBytes(p['bytes']),
      writeLocal: p['writeLocal'] != false,
    );
    return _snapshotResponse(request, snapshot);
  }

  Future<RuntimeResponse> _handleEnqueueDelete(RuntimeRequest request) async {
    final p = request.params;
    final snapshot = await engine.enqueueDelete(
      _scopeOf(p)!,
      _identityOf(p)!,
      _pathOf(p),
      removeLocal: p['removeLocal'] != false,
    );
    return _snapshotResponse(request, snapshot);
  }

  Future<RuntimeResponse> _handleMarkTooLarge(RuntimeRequest request) async {
    final p = request.params;
    final snapshot = await engine.markTooLarge(
      _scopeOf(p)!,
      _identityOf(p)!,
      _pathOf(p),
      (p['size']! as num).toInt(),
    );
    return _snapshotResponse(request, snapshot);
  }

  Future<RuntimeResponse> _handleRefencePending(RuntimeRequest request) async {
    final p = request.params;
    final snapshot = await engine.refencePending(_scopeOf(p)!, _identityOf(p)!);
    return _snapshotResponse(request, snapshot);
  }

  Future<RuntimeResponse> _handleFlush(RuntimeRequest request) async {
    final p = request.params;
    final snapshot = await engine.flush(
      _scopeOf(p)!,
      _identityOf(p)!,
      respectRetryAt: p['respectRetryAt'] == true,
    );
    return _snapshotResponse(request, snapshot);
  }

  Future<RuntimeResponse> _handlePull(RuntimeRequest request) async {
    final p = request.params;
    final snapshot = await engine.pull(
      _scopeOf(p)!,
      _identityOf(p)!,
      forceReconcile: p['forceReconcile'] == true,
    );
    return _snapshotResponse(request, snapshot);
  }

  Future<RuntimeResponse> _handleHydrate(RuntimeRequest request) async {
    final p = request.params;
    final snapshot = await engine.hydrate(
      _scopeOf(p)!,
      _identityOf(p)!,
      _pathOf(p),
    );
    return _snapshotResponse(request, snapshot);
  }

  Future<RuntimeResponse> _handleEvictToBudget(RuntimeRequest request) async {
    final p = request.params;
    final snapshot = await engine.evictToBudget(
      _scopeOf(p)!,
      _identityOf(p)!,
      (p['budgetBytes']! as num).toInt(),
    );
    return _snapshotResponse(request, snapshot);
  }

  Future<RuntimeResponse> _handleResolveKeepLocal(
    RuntimeRequest request,
  ) async {
    final p = request.params;
    final snapshot = await engine.resolveConflictKeepLocal(
      _scopeOf(p)!,
      _identityOf(p)!,
      _pathOf(p),
    );
    return _snapshotResponse(request, snapshot);
  }

  Future<RuntimeResponse> _handleResolveAcceptRemote(
    RuntimeRequest request,
  ) async {
    final p = request.params;
    final snapshot = await engine.resolveConflictAcceptRemote(
      _scopeOf(p)!,
      _identityOf(p)!,
      _pathOf(p),
    );
    return _snapshotResponse(request, snapshot);
  }

  Future<RuntimeResponse> _handleSnapshot(RuntimeRequest request) async {
    final p = request.params;
    final loaded = await engine.store.load(p['scopeKey']! as String);
    return RuntimeResponse.ok(
      id: request.id,
      result: {'snapshot': encodeDriveSnapshot(loaded)},
    );
  }

  Future<RuntimeResponse> _handleNoteLocalMutation(
    RuntimeRequest request,
  ) async {
    final p = request.params;
    engine.noteLocalMutation(_pathOf(p));
    return RuntimeResponse.ok(id: request.id);
  }

  Future<RuntimeResponse> _handlePing(RuntimeRequest request) async {
    return RuntimeResponse.ok(id: request.id, result: {'pong': true});
  }
}
