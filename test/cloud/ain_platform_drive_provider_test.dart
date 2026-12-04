import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// gh-2618 T5 — AinPlatformDriveProvider: the pure-Dart
/// [DriveSyncProvider] over the AIN platform `/platform/v1/drive/*` routes.
/// The HTTP transport is injected (lib/ stays web-compilable; hosts wire
/// package:http). Covered: platform ⇄ contract JSON mapping (UT-MAP-1),
/// item-wise path validation (UT-PATH-1/I4), capabilities (UT-CAPS-1),
/// conditional upload (409/412 → conflict), 401 → reauth, changes fallback
/// listing with the 10 000 cap (E4), quota, and the no-token zero-network
/// rule.
void main() {
  const identity = CloudIdentity(
    tenantId: 'tenant-a',
    subject: 'subject-a',
    deviceId: 'device-a',
    authGeneration: 1,
  );
  final scope = DriveMountScope.forIdentity(
    providerId: 'ain-platform',
    connectionId: 'connection-a',
    identity: identity,
    mount: '/drive',
  );

  final endpoint = Uri.parse('https://drive.example.com/platform/v1');

  RecordingTransport recording(List<DriveHttpResponse> responses) =>
      RecordingTransport(responses);

  const sessionTokenValue = 'unit-test-bearer-value';

  AinPlatformDriveProvider provider(
    RecordingTransport transport, {
    String? bearer = sessionTokenValue,
  }) => AinPlatformDriveProvider(
    endpoint: endpoint,
    sessionTokenProvider: bearer == null ? null : () async => bearer,
    transport: transport.call,
  );
  DriveHttpResponse jsonOk(Map<String, Object?> body) => DriveHttpResponse(
    200,
    body: utf8.encode(jsonEncode(body)),
    headers: const {'content-type': 'application/json'},
  );

  test('UT-MAP-1: platform item JSON maps onto RemoteDriveItem', () async {
    final transport = recording([
      jsonOk({
        'items': [
          {
            'id': 'f1',
            'path': 'sessions/a/report.md',
            'size': 42,
            'mime': 'text/markdown',
            'sha256': 'abc123',
            'revision': 'r7',
            'pending': false,
            'deleted_at': null,
            'updated_at': '2026-01-01T00:00:00Z',
          },
        ],
      }),
    ]);
    final result = await provider(
      transport,
    ).list(DriveListRequest(scope: scope, path: DrivePath.parse('/drive')));
    expect(result.isOk, isTrue);
    final item = result.valueOrNull!.single;
    expect(item.path.absolute, '/drive/sessions/a/report.md');
    expect(item.revision, 'r7');
    expect(item.sha256, 'abc123');
    expect(item.size, 42);
    expect(item.mime, 'text/markdown');
    expect(item.deleted, isFalse);
    expect(
      item.modifiedAt.toUtc(),
      DateTime.parse('2026-01-01T00:00:00Z'),
      reason: 'updated_at feeds placeholder modifiedAt',
    );
  });

  test(
    'UT-MAP-1b: deleted_at maps to a tombstone, pending items are skipped',
    () async {
      final transport = recording([
        jsonOk({
          'items': [
            {
              'id': 'f2',
              'path': 'sessions/gone.md',
              'size': 0,
              'revision': 'r8',
              'deleted_at': '2026-01-02T00:00:00Z',
            },
            {
              'id': 'f3',
              'path': 'sessions/pending.md',
              'size': 5,
              'revision': 'r9',
              'pending': true,
            },
          ],
        }),
      ]);
      final result = await provider(
        transport,
      ).list(DriveListRequest(scope: scope, path: DrivePath.parse('/drive')));
      final items = result.valueOrNull!;
      expect(items, hasLength(1), reason: 'pending items are not yet ready');
      expect(items.single.path.absolute, '/drive/sessions/gone.md');
      expect(items.single.deleted, isTrue, reason: 'deleted_at → tombstone');
      expect(items.single.revision, 'r8');
    },
  );

  test(
    'UT-PATH-1: remote paths escaping the mount are rejected item-wise (I4)',
    () async {
      final transport = recording([
        jsonOk({
          'items': [
            {
              'id': 'e1',
              'path': '../../escape.md',
              'size': 1,
              'revision': 'r1',
            },
            {'id': 'e2', 'path': '/etc/passwd', 'size': 1, 'revision': 'r2'},
            {'id': 'e3', 'path': 'sessions/ok.md', 'size': 1, 'revision': 'r3'},
            {
              'id': 'e4',
              'path': 'sessions/nu\x00l.md',
              'size': 1,
              'revision': 'r4',
            },
            {
              'id': 'e5',
              'path': 'sessions/a/../b.md',
              'size': 1,
              'revision': 'r5',
            },
            {'id': 'e6', 'path': '', 'size': 1, 'revision': 'r6'},
          ],
        }),
      ]);
      final result = await provider(
        transport,
      ).list(DriveListRequest(scope: scope, path: DrivePath.parse('/drive')));
      expect(result.isOk, isTrue);
      final paths = result.valueOrNull!.map((item) => item.path.absolute);
      expect(paths, [
        '/drive/sessions/ok.md',
      ], reason: 'every hostile item skipped');
      expect(
        transport.requests.single.url.queryParameters['prefix'],
        isNotNull,
        reason: 'the request itself stays well-formed',
      );
    },
  );

  test('UT-CAPS-1: capabilities declare move:false and honor the size cap', () {
    final transport = recording([]);
    final defaults = provider(transport).capabilities;
    expect(defaults.move, isFalse, reason: 'rename captures as upload+delete');
    expect(defaults.conditionalWrites, isTrue);
    expect(defaults.revisions, isTrue);
    expect(defaults.hashes, isTrue);
    expect(defaults.maxFileBytes, AinPlatformDriveProvider.defaultMaxFileBytes);
    expect(
      AinPlatformDriveProvider.defaultMaxFileBytes,
      4 * 1024 * 1024 * 1024,
    );

    final custom = AinPlatformDriveProvider(
      endpoint: endpoint,
      sessionTokenProvider: () async => 't',
      transport: transport.call,
      maxFileBytes: 1024,
    ).capabilities;
    expect(custom.maxFileBytes, 1024);
  });

  test(
    'upload opens a pending revision then PUTs content with base_revision',
    () async {
      final transport = recording([
        jsonOk({'id': 'f9', 'revision': 'r10', 'pending': true}),
        jsonOk({'id': 'f9', 'revision': 'r11', 'sha256': 'deadbeef'}),
      ]);
      final bytes = Uint8List.fromList(utf8.encode('payload'));
      final result = await provider(transport).upload(
        DriveUploadRequest(
          scope: scope,
          path: DrivePath.parse('/drive/sessions/doc.md'),
          bytes: bytes,
          operationId: 'op-12345678',
          baseRevision: 'r9',
          contentType: 'text/markdown',
          authGeneration: identity.authGeneration,
        ),
      );
      expect(result.isOk, isTrue);
      expect(result.valueOrNull!.revision, 'r11');

      expect(transport.requests, hasLength(2));
      final post = transport.requests[0];
      expect(post.method, 'POST');
      expect(post.url.toString(), endsWith('/drive/files'));
      final postedBody =
          jsonDecode(utf8.decode(post.body!)) as Map<String, Object?>;
      expect(postedBody['path'], 'sessions/doc.md');
      expect(postedBody['base_revision'], 'r9');
      expect(postedBody['sha256'], cryptoSha256(bytes));
      expect(post.headers['authorization'], 'Bearer $sessionTokenValue');
      expect(post.headers['idempotency-key'], 'op-12345678');

      final put = transport.requests[1];
      expect(put.method, 'PUT');
      expect('$put.url', contains('/drive/files/f9/content'));
      expect(put.body, bytes);
      expect(put.headers['if-match'], 'r10');
    },
  );

  test(
    'conditional write failure (409/412) maps to preconditionFailed',
    () async {
      for (final status in [409, 412]) {
        final transport = recording([
          jsonOk({'id': 'f9', 'revision': 'r10', 'pending': true}),
          DriveHttpResponse(status, body: utf8.encode('{"error":"conflict"}')),
        ]);
        final result = await provider(transport).upload(
          DriveUploadRequest(
            scope: scope,
            path: DrivePath.parse('/drive/sessions/doc.md'),
            bytes: Uint8List.fromList(utf8.encode('x')),
            operationId: 'op-12345678',
            baseRevision: 'r9',
          ),
        );
        expect(result.isOk, isFalse, reason: 'status $status');
        expect(
          result.error!.kind,
          DriveErrorKind.preconditionFailed,
          reason: 'status $status',
        );
      }
    },
  );

  test('401 maps to providerReauthRequired', () async {
    final transport = recording([const DriveHttpResponse(401, body: [])]);
    final result = await provider(
      transport,
    ).list(DriveListRequest(scope: scope, path: DrivePath.parse('/drive')));
    expect(result.error!.kind, DriveErrorKind.providerReauthRequired);
  });

  test(
    'no session token: typed reauth failure and ZERO transport calls',
    () async {
      final transport = recording([]);
      final result = await provider(
        transport,
        bearer: null,
      ).list(DriveListRequest(scope: scope, path: DrivePath.parse('/drive')));
      expect(result.error!.kind, DriveErrorKind.providerReauthRequired);
      expect(
        transport.requests,
        isEmpty,
        reason: 'signed out means zero network (AC8 exfiltration gate)',
      );
    },
  );

  test('download resolves the item then fetches its content', () async {
    final itemJson = {
      'id': 'f1',
      'path': 'sessions/a/report.md',
      'size': 7,
      'sha256': cryptoSha256(utf8.encode('# hello')),
      'revision': 'r7',
    };
    final transport = recording([
      jsonOk({
        'items': [itemJson],
      }),
      DriveHttpResponse(200, body: utf8.encode('# hello')),
    ]);
    final result = await provider(
      transport,
    ).download(scope, DrivePath.parse('/drive/sessions/a/report.md'));
    expect(result.isOk, isTrue);
    expect(utf8.decode(result.valueOrNull!.bytes), '# hello');
    expect(result.valueOrNull!.item.revision, 'r7');
    expect(
      transport.requests.last.url.path,
      endsWith('/drive/files/f1/content'),
    );
  });

  test(
    'UT-DELETE-1: delete resolves the item, sends DELETE with base_revision',
    () async {
      final itemJson = {
        'id': 'f1',
        'path': 'sessions/a/old.md',
        'size': 1,
        'revision': 'r2',
      };
      final transport = recording([
        jsonOk({
          'items': [itemJson],
        }),
        jsonOk({
          'id': 'f1',
          'path': 'sessions/a/old.md',
          'size': 1,
          'revision': 'r3',
          'deleted': true,
        }),
      ]);
      final result = await provider(transport).delete(
        DriveDeleteRequest(
          scope: scope,
          path: DrivePath.parse('/drive/sessions/a/old.md'),
          operationId: 'op-del-1',
          baseRevision: 'r2',
        ),
      );
      expect(result.isOk, isTrue);
      expect(result.valueOrNull!.revision, 'r3');
      final deleteCall = transport.requests.last;
      expect(deleteCall.method, 'DELETE');
      expect(deleteCall.url.path, endsWith('/drive/files/f1'));
      expect(deleteCall.url.queryParameters['base_revision'], 'r2');
    },
  );

  test(
    'changes prefers the platform cursor endpoint, falls back to listing',
    () async {
      // 1. changes endpoint exists → items + nextCursor passthrough.
      final direct = recording([
        jsonOk({
          'items': [
            {'id': 'x', 'path': 'sessions/x.md', 'size': 1, 'revision': 'r2'},
          ],
          'next_cursor': 'c-42',
          'has_more': false,
        }),
      ]);
      final directPage = await provider(
        direct,
      ).changes(DriveChangesRequest(scope: scope, cursor: 'c-41'));
      expect(direct.requests.single.url.toString(), contains('/drive/changes'));
      expect(directPage.valueOrNull!.nextCursor, 'c-42');

      // 2. changes endpoint missing (404) → full listing fallback with
      //    tombstones included.
      final fallback = recording([
        const DriveHttpResponse(404, body: []),
        jsonOk({
          'items': [
            {
              'id': 'y',
              'path': 'sessions/y.md',
              'size': 1,
              'revision': 'r3',
              'deleted_at': '2026-01-03T00:00:00Z',
            },
          ],
          'next_cursor': null,
        }),
      ]);
      final fallbackPage = await provider(
        fallback,
      ).changes(DriveChangesRequest(scope: scope, cursor: null));
      expect(fallbackPage.isOk, isTrue);
      expect(fallbackPage.valueOrNull!.items.single.deleted, isTrue);
      expect(
        fallback.requests.last.url.queryParameters['include_deleted'],
        '1',
      );
    },
  );

  test(
    'E4: fallback listing beyond the cap fails transiently (cursor required)',
    () async {
      final responses = <DriveHttpResponse>[
        const DriveHttpResponse(404, body: []),
      ];
      // Two full pages of items, no next_cursor — the fallback cannot promise
      // completeness at this size, so it must fail typed-transient.
      final page = {
        'items': [
          for (var i = 0; i < 600; i++)
            {
              'id': 'i$i',
              'path': 'sessions/f$i.md',
              'size': 1,
              'revision': 'r',
            },
        ],
      };
      final firstPage = {...page, 'next_cursor': 'page-2'};
      responses.add(jsonOk(firstPage));
      responses.add(jsonOk(page));
      final transport = recording(responses);
      final result = await AinPlatformDriveProvider(
        endpoint: endpoint,
        sessionTokenProvider: () async => sessionTokenValue,
        transport: transport.call,
        fallbackChangesCap: 1000,
      ).changes(DriveChangesRequest(scope: scope, cursor: null));
      expect(result.isOk, isFalse);
      expect(result.error!.kind, DriveErrorKind.transient);
      expect(result.error!.message, contains('cursor required'));
    },
  );

  test('quota maps the platform response', () async {
    final transport = recording([
      jsonOk({'used_bytes': 100, 'limit_bytes': 1000}),
    ]);
    final quota = await provider(transport).remainingQuotaBytes(scope);
    expect(quota.isOk, isTrue);
    expect(quota.valueOrNull, 900);
  });

  test('quota exceeded upload surfaces the typed quota state (E6)', () async {
    final transport = recording([
      jsonOk({'id': 'f9', 'revision': 'r10', 'pending': true}),
      DriveHttpResponse(
        403,
        body: utf8.encode('{"error":{"code":"quota_exceeded"}}'),
      ),
    ]);
    final result = await provider(transport).upload(
      DriveUploadRequest(
        scope: scope,
        path: DrivePath.parse('/drive/sessions/big.md'),
        bytes: Uint8List.fromList(utf8.encode('x')),
        operationId: 'op-12345678',
      ),
    );
    expect(result.error!.kind, DriveErrorKind.quotaExceeded);
  });

  test('UT-CAPS-1b: the default upload cap is the platform 4 GiB', () {
    // Ticket #2618 (AIN card): 4 GiB default — the real gate is the
    // account quota, never a small fixed cap (review thread 2).
    expect(
      AinPlatformDriveProvider.defaultMaxFileBytes,
      4 * 1024 * 1024 * 1024,
    );
    expect(
      FaDriveSyncConfig.defaultMaxFileBytes,
      AinPlatformDriveProvider.defaultMaxFileBytes,
    );
  });

  test(
    'UT-CURSOR-1: the pagination cursor rides the page, not shared state',
    () async {
      // An overlapping hydrate/list used to overwrite the shared
      // `_nextCursor` between changes()' fetch and its read (review
      // thread 4) — the feed silently skipped a page. Scripted so both
      // responses complete before either continuation reads the cursor:
      // the interleaving order below is exactly the corruption window.
      final changesPage = Completer<DriveHttpResponse>();
      final listPage = Completer<DriveHttpResponse>();
      Future<DriveHttpResponse> transport(DriveHttpRequest request) async {
        if (request.url.path.endsWith('/drive/changes')) {
          return changesPage.future;
        }
        return listPage.future;
      }

      final p = AinPlatformDriveProvider(
        endpoint: endpoint,
        sessionTokenProvider: () async => sessionTokenValue,
        transport: transport,
      );
      final changesFuture = p.changes(
        DriveChangesRequest(scope: scope, cursor: 'seed'),
      );
      final listFuture = p.list(
        DriveListRequest(scope: scope, path: DrivePath.parse('/drive')),
      );
      // Complete changes FIRST, list SECOND — both before their
      // continuations re-read the (formerly shared) field.
      changesPage.complete(
        jsonOk({
          'items': [
            {
              'id': 'c1',
              'path': 'sessions/changed.md',
              'size': 1,
              'revision': 'r1',
            },
          ],
          'next_cursor': 'cursor-from-changes',
        }),
      );
      listPage.complete(
        jsonOk({
          'items': [
            {
              'id': 'l1',
              'path': 'sessions/listed.md',
              'size': 2,
              'revision': 'r2',
            },
          ],
          'next_cursor': 'cursor-from-list',
        }),
      );
      final page = await changesFuture;
      expect(page.isOk, isTrue);
      expect(
        page.valueOrNull!.nextCursor,
        'cursor-from-changes',
        reason: 'an overlapping list() must not corrupt the changes cursor',
      );
      expect((await listFuture).isOk, isTrue);
    },
  );

  test(
    'UT-SECRET-1: hostile error bodies are redacted before they persist',
    () async {
      const jwt =
          'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJkby1ub3QtbGVhayJ9.c2VjcmV0LXNpZ25hdHVyZQ';
      final transport = recording([
        DriveHttpResponse(
          500,
          body: utf8.encode(
            'upstream said: Bearer $sessionTokenValue jwt=$jwt "Bearer deadbeef-secret"',
          ),
        ),
      ]);
      final result = await provider(
        transport,
      ).list(DriveListRequest(scope: scope, path: DrivePath.parse('/drive')));
      expect(result.isOk, isFalse);
      final message = result.error!.message;
      expect(message, isNot(contains(sessionTokenValue)));
      expect(message, isNot(contains('eyJ')));
      expect(message, isNot(contains('deadbeef-secret')));
      expect(message.length, lessThan(240));
      // Same redaction bar for the typed failure path the engine persists:
      // `providerDetails` comes straight from this message.
    },
  );
}

/// Scripted transport capturing every request (test fake, no network).
final class RecordingTransport {
  RecordingTransport(this.responses);
  final List<DriveHttpResponse> responses;
  final requests = <DriveHttpRequest>[];
  var cursor = 0;

  Future<DriveHttpResponse> call(DriveHttpRequest request) async {
    requests.add(request);
    if (cursor >= responses.length) {
      return const DriveHttpResponse(500, body: []);
    }
    return responses[cursor++];
  }
}
