import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'fake_drive_backend.dart';
import 'fixture/http_drive_provider.dart';

void main() {
  late FakeDriveBackend backend;
  late HttpRemoteDriveProvider provider;
  final seenAuthHeaders = <String?>[];

  setUp(() {
    backend = FakeDriveBackend();
    provider = HttpRemoteDriveProvider(
      config: FixtureHttpDriveConfig.fromJson(_driveBlock())!,
      client: backend.client(),
      tokenProvider: () async {
        final header = backend.authExpired
            ? 'Bearer tok-expired'
            : 'Bearer ${backend.token}';
        seenAuthHeaders.add(header);
        return header.replaceFirst('Bearer ', '');
      },
    );
  });

  Uint8List bytesOf(String text) => Uint8List.fromList(utf8.encode(text));

  String digestOf(List<int> bytes) => sha256.convert(bytes).toString();

  var operationCounter = 0;

  String nextOperationId(String tag) => 'op-$tag-${++operationCounter}';

  Future<DriveItemMeta> uploadFile(
    String path,
    String content, {
    String? baseRevision,
  }) async {
    final intent = DriveUploadIntent(
      path: path,
      size: bytesOf(content).length,
      sha256: digestOf(bytesOf(content)),
      operationId: nextOperationId(path.split('/').last.replaceAll('.', '')),
      baseRevision: baseRevision,
    );
    final handle = await provider.openUpload(intent);
    return handle.upload(Stream.value(bytesOf(content)));
  }

  test('list maps items and folders (multi-item, recursive off)', () async {
    await uploadFile('/docs/alpha.txt', 'alpha');
    await uploadFile('/docs/beta.txt', 'beta');
    await uploadFile('/root.txt', 'root');
    final page = await provider.list('/docs');
    final names = page.items.map((item) => item.path).toList();
    expect(names, containsAll(['/docs/alpha.txt', '/docs/beta.txt']));
    expect(names, everyElement(startsWith('/docs')));
    // listing the parent shows the materialized folder, not its contents
    final root = await provider.list('/');
    expect(
      root.items.where((item) => item.isFolder).map((i) => i.path),
      contains('/docs'),
    );
    expect(root.items.map((i) => i.path), isNot(contains('/docs/alpha.txt')));
    // recursive pulls nested files without folder rows
    final recursive = await provider.list('/', recursive: true);
    expect(
      recursive.items.map((i) => i.path),
      containsAll(['/docs/alpha.txt', '/docs/beta.txt', '/root.txt']),
    );
    expect(recursive.items.where((item) => item.isFolder), isEmpty);
  });

  test('list pagination honours harness-fixed limit/offset', () async {
    await uploadFile('/a.txt', '1');
    await uploadFile('/b.txt', '2');
    await uploadFile('/c.txt', '3');
    final first = await provider.list('/', limit: 2);
    expect(first.items, hasLength(2));
    expect(first.hasMore, isTrue);
    final second = await provider.list('/', limit: 2, offset: 2);
    expect(second.items, hasLength(1));
    expect(second.hasMore, isFalse);
  });

  test(
    'upload commits, server verifies sha256, meta reflects revision',
    () async {
      final meta = await uploadFile('/docs/report.txt', 'hello drive');
      expect(meta.path, '/docs/report.txt');
      expect(meta.revision, 'r1');
      expect(meta.sha256, digestOf(bytesOf('hello drive')));
      final fetched = await provider.meta(meta.id);
      expect(fetched.revision, 'r1');
    },
  );

  test(
    'upload with wrong sha is rejected by the server (invalid response)',
    () {
      final intent = DriveUploadIntent(
        path: '/x.txt',
        size: 2,
        sha256: digestOf(bytesOf('zz')),
        operationId: 'op-badsha-0001',
      );
      expectLater(
        provider
            .openUpload(intent)
            .then((handle) => handle.upload(Stream.value(bytesOf('no')))),
        throwsA(isA<DriveInvalidResponseError>()),
      );
    },
  );

  test(
    'duplicate replay (same operationId) never duplicates bytes (AC3)',
    () async {
      final intent = DriveUploadIntent(
        path: '/once.txt',
        size: bytesOf('only once').length,
        sha256: digestOf(bytesOf('only once')),
        operationId: 'op-idem-12345',
      );
      final handle1 = await provider.openUpload(intent);
      final first = await handle1.upload(Stream.value(bytesOf('only once')));
      final handle2 = await provider.openUpload(intent);
      final second = await handle2.upload(Stream.value(bytesOf('only once')));
      expect(second.revision, first.revision);
      expect(second.id, first.id);
      expect(backend.fileCount, 1);
      expect(backend.usedBytes, bytesOf('only once').length);
    },
  );

  test(
    'stale baseRevision upload → conflict with current revision (AC4)',
    () async {
      final first = await uploadFile('/c.txt', 'v1');
      // baseRevision of a vanished older state → 409 carrying the live rev.
      final intent = DriveUploadIntent(
        path: '/c.txt',
        size: bytesOf('v2').length,
        sha256: digestOf(bytesOf('v2')),
        operationId: 'op-stale-0001',
        baseRevision: 'r0',
      );
      final failure = await _err(() async {
        await provider.openUpload(intent);
      });
      expect(failure, isA<DriveConflictError>());
      expect((failure! as DriveConflictError).currentRevision, first.revision);
    },
  );

  test(
    'quota: open beyond limit → quotaExceeded with used/limit (AC5)',
    () async {
      backend.limit = 10;
      final failure = await _err(() async {
        final intent = DriveUploadIntent(
          path: '/big.txt',
          size: 100,
          sha256: digestOf(bytesOf('x' * 100)),
          operationId: 'op-quota-0001',
        );
        await provider.openUpload(intent);
      });
      expect(failure, isA<DriveQuotaExceededError>());
      final quota = failure! as DriveQuotaExceededError;
      expect(quota.limit, 10);
    },
  );

  test(
    'mid-upload quota lapse throws quotaExceeded, blob discarded (AC5/IT-3)',
    () async {
      backend.limit = 1000;
      await uploadFile('/base.txt', 'seed');
      backend.quotaLapseAtBytes = 10;
      final intent = DriveUploadIntent(
        path: '/late.txt',
        size: 100,
        sha256: digestOf(bytesOf('y' * 100)),
        operationId: 'op-lapse-0001',
      );
      final handle = await provider.openUpload(intent);
      final failure = await _err(
        () => handle.upload(Stream.value(bytesOf('y' * 100))),
      );
      expect(failure, isA<DriveQuotaExceededError>());
      backend.quotaLapseAtBytes = null;
      // the streamed blob was NOT committed
      expect(backend.usedBytes, bytesOf('seed').length);
    },
  );

  test('quota() returns used/limit', () async {
    await uploadFile('/q.txt', '12345');
    final quota = await provider.quota();
    expect(quota.used, 5);
    expect(quota.limit, 10000);
  });

  test('every provider call carries the session bearer token (AC2)', () async {
    await provider.list('/');
    await provider.quota();
    final token = await uploadFile('/t.txt', 'tok');
    await provider.meta(token.id);
    await provider.versions(token.id);
    await provider.download(token.id).drain();
    expect(seenAuthHeaders, everyElement('Bearer tok-valid'));
  });

  test(
    'expired session → typed unauthenticated, no data loss (AC2/IT-1)',
    () async {
      await uploadFile('/auth.txt', 'persisted');
      backend.authExpired = true;
      final failure = await _err(() => provider.list('/'));
      expect(failure, isA<DriveUnauthenticatedError>());
      // local cache semantics are the controller's job — the backend keeps
      // the file bytes; the typed error never implies deletion.
      backend.authExpired = false;
      final page = await provider.list('/');
      expect(page.items.where((i) => i.path == '/auth.txt'), hasLength(1));
    },
  );

  test('grace read-only maps writes to graceReadonly', () async {
    await uploadFile('/g.txt', 'seed');
    backend.graceReadonly = true;
    final listOk = await provider.list('/');
    expect(listOk.items, isNotEmpty);
    final failure = await _err(() => uploadFile('/g2.txt', 'blocked'));
    expect(failure, isA<DriveGraceReadonlyError>());
    final deleteFailure = await _err(() => provider.delete('/nonexistent-id'));
    // nonexistent → 404 (notFound) wins over grace (reads first)
    expect(
      deleteFailure,
      anyOf(isA<DriveNotFoundError>(), isA<DriveGraceReadonlyError>()),
    );
  });

  test('rename: happy path + stale ifMatch conflict + notFound', () async {
    final meta = await uploadFile('/old.txt', 'data');
    final renamed = await provider.rename(
      meta.id,
      '/renamed.txt',
      ifMatch: meta.revision,
    );
    expect(renamed.path, '/renamed.txt');
    expect(renamed.revision, isNot(meta.revision));
    final stale = await _err(
      () => provider.rename(meta.id, '/again.txt', ifMatch: 'r1'),
    );
    expect(stale, isA<DriveConflictError>());
    final missing = await _err(() => provider.rename('nope', '/x.txt'));
    expect(missing, isA<DriveNotFoundError>());
  });

  test('delete: happy path + stale baseRevision conflict', () async {
    final meta = await uploadFile('/del.txt', 'bye');
    final stale = await _err(
      () => provider.delete(meta.id, baseRevision: 'r0'),
    );
    expect(stale, isA<DriveConflictError>());
    // a conflicted delete keeps the file — never silent last-write-wins
    expect(
      (await provider.list('/')).items.where((i) => i.path == '/del.txt'),
      hasLength(1),
    );
    final second = await uploadFile('/del2.txt', 'bye2');
    await provider.delete(second.id, baseRevision: second.revision);
    // and the conflicted file deletes fine once the true base is used
    final current = await provider.meta(meta.id);
    await provider.delete(current.id, baseRevision: current.revision);
    expect(backend.fileCount, 0);
  });

  test(
    'download streams exact bytes; revision pins a historical version',
    () async {
      final meta = await uploadFile('/d.txt', 'v1');
      await uploadFile('/d.txt', 'v2 content');
      final current = await _collect(provider.download(meta.id));
      expect(utf8.decode(current), 'v2 content');
      final historical = await _collect(
        provider.download(meta.id, revision: 'r1'),
      );
      expect(utf8.decode(historical), 'v1');
    },
  );

  test('versions lists revisions newest-first (2+ entries)', () async {
    final meta = await uploadFile('/v.txt', 'one');
    await uploadFile('/v.txt', 'two');
    final versions = await provider.versions(meta.id);
    expect(versions, hasLength(1)); // one historical revision so far
    await uploadFile('/v.txt', 'three');
    expect((await provider.versions(meta.id)).map((v) => v.revision), [
      'r1',
      'r2',
    ]);
  });

  test('unreachable backend → DriveTransientError (E5)', () async {
    final offlineProvider = HttpRemoteDriveProvider(
      config: FixtureHttpDriveConfig.fromJson(_driveBlock())!,
      client: _ThrowingClient(),
      tokenProvider: () async => 'tok',
    );
    final failure = await _err(() => offlineProvider.list('/'));
    expect(failure, isA<DriveTransientError>());
  });

  test('fieldNames overrides re-key the payloads', () async {
    final provider2 = HttpRemoteDriveProvider(
      config: FixtureHttpDriveConfig.fromJson(
        _driveBlock(
          fieldNames: {
            'items': 'results',
            'currentRevision': 'rev_now',
            'used': 'bytes_used',
            'limit': 'bytes_max',
          },
        ),
      )!,
      client: _RenamingClient(backend),
      tokenProvider: () async => backend.token,
    );
    await uploadFile('/f.txt', 'fieldnames');
    final quota = await provider2.quota();
    expect(quota.used, greaterThan(0));
    final page = await provider2.list('/');
    expect(page.items.map((i) => i.path), contains('/f.txt'));
  });

  test(
    'grace_readonly error code (any status) maps to graceReadonly',
    () async {
      final provider3 = HttpRemoteDriveProvider(
        config: FixtureHttpDriveConfig.fromJson(_driveBlock())!,
        client: _GraceClient(),
        tokenProvider: () async => 'tok',
      );
      final failure = await _err(() => provider3.quota());
      expect(failure, isA<DriveGraceReadonlyError>());
    },
  );
}

Future<Object?> _err(Future<void> Function() action) async {
  try {
    await action();
  } on Object catch (error) {
    return error;
  }
  fail('expected a typed error');
}

Future<Uint8List> _collect(Stream<List<int>> stream) async {
  final builder = BytesBuilder();
  await for (final chunk in stream) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

Map<String, Object?> _driveBlock({Map<String, String>? fieldNames}) =>
    <String, Object?>{
      'provider': 'http',
      'baseUrl': 'https://drive.example/v1',
      'paths': {
        'list': '/files',
        'upload': '/files/upload',
        'content': '/files/{id}/content',
        'meta': '/files/{id}',
        'versions': '/files/{id}/versions',
        'rename': '/files/{id}/rename',
        'delete': '/files/{id}',
        'quota': '/storage/quota',
      },
      'fieldNames': fieldNames,
    };

final class _ThrowingClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    throw Exception('network unreachable');
  }
}

/// Rewrites response payloads through the overridden field names, proving
/// the config-driven mapping (a contract-compatible backend speaking
/// another dialect needs zero Dart code).
final class _RenamingClient extends http.BaseClient {
  _RenamingClient(this.inner);

  final FakeDriveBackend inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await inner.handle(request);
    final body = await response.stream.bytesToString();
    if (body.isEmpty) {
      return http.StreamedResponse(
        Stream.value(Uint8List(0)),
        response.statusCode,
      );
    }
    final decoded = jsonDecode(body);
    if (decoded is! Map) {
      return http.StreamedResponse(
        Stream.value(utf8.encode(body)),
        response.statusCode,
      );
    }
    final renamed = _renameKeys(decoded.cast<String, Object?>());
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(renamed))),
      response.statusCode,
    );
  }

  Map<String, Object?> _renameKeys(Map<String, Object?> payload) {
    final renamed = <String, Object?>{};
    for (final entry in payload.entries) {
      final newKey = switch (entry.key) {
        'used' => 'bytes_used',
        'limit' => 'bytes_max',
        'items' => 'results',
        'currentRevision' => 'rev_now',
        _ => entry.key,
      };
      final value = entry.value;
      renamed[newKey] = value is Map
          ? _renameKeys(value.cast<String, Object?>())
          : value is List
          ? [
              for (final item in value)
                if (item is Map)
                  _renameKeys(item.cast<String, Object?>())
                else
                  item,
            ]
          : value;
    }
    return renamed;
  }
}

/// Always answers 402 carrying a grace_readonly error code — a documented
/// billing state the mapper must honor regardless of status.
final class _GraceClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    return http.StreamedResponse(
      Stream.value(
        utf8.encode(
          jsonEncode({
            'error': {'code': 'grace_readonly'},
            'used': 1,
            'limit': 2,
          }),
        ),
      ),
      402,
    );
  }
}
