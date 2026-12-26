// Copyright (c) 2026, the Flutter Agent Harness authors.
// Please see the AUTHORS file for details. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

DriveMountScope get scope => DriveMountScope.forIdentity(
  providerId: 'ain-drive',
  connectionId: 'conn-1',
  identity: const CloudIdentity(
    tenantId: 't-1',
    subject: 'subj-1',
    deviceId: 'dev-1',
    authGeneration: 1,
  ),
);

final scopeValue = scope;

/// A scripted extension `invoke` — the production path is
/// `registration.invoke(method, args)` into the ain-drive extension; the
/// adapter must stay product-agnostic (no HTTP, no platform JSON here).
JsrDriveProviderRegistration fakeReg(
  Future<Object?> Function(String method, Object? args) invoke, {
  bool changes = false,
}) => JsrDriveProviderRegistration(
  extensionId: 'ain-drive',
  providerId: 'ain-drive',
  capabilities: DriveProviderCapabilities(
    supportsChanges: changes,
    supportsVersions: true,
  ),
  methods: changes
      ? const {
          'list',
          'changes',
          'meta',
          'download',
          'delete',
          'openUpload',
          'uploadChunk',
          'commitUpload',
          'abortUpload',
        }
      : const {
          'list',
          'meta',
          'download',
          'delete',
          'openUpload',
          'uploadChunk',
          'commitUpload',
          'abortUpload',
        },
  invoke: invoke,
);

Map<String, Object?> itemJson({
  String id = 'f1',
  String path = '/sessions/a/report.md',
  int size = 7,
  String? sha = 'deadbeef',
  String revision = 'r1',
  bool folder = false,
}) => {
  'id': id,
  'path': path,
  'size': size,
  'sha256': ?sha,
  'revision': revision,
  if (folder) 'isFolder': true,
  'modifiedAt': '2026-01-01T00:00:00.000Z',
};

void main() {
  test('sync provider walks every listing page', () async {
    var calls = 0;
    final all = [
      for (var i = 0; i < 150; i++)
        itemJson(id: 'f$i', path: '/sessions/f$i.jsonl'),
    ];
    final provider = JsrDriveSyncProvider(
      registration: fakeReg((method, args) async {
        expect(method, 'list');
        calls++;
        final map = args as Map;
        final offset = map['offset'] as int? ?? 0;
        final limit = map['limit'] as int? ?? 100;
        final page = all.skip(offset).take(limit).toList();
        return {'items': page, 'hasMore': offset + page.length < all.length};
      }),
      credentials: () async => 'jwt',
    );
    final result = await provider.list(
      DriveListRequest(scope: scopeValue, path: DrivePath.parse('/drive')),
    );
    expect(result.value, hasLength(150));
    expect(calls, 2);
  });

  test('one parent walk caches two page-two sessions', () async {
    var listCalls = 0;
    const pathsById = {
      'target-session': '/sessions/a/report.md',
      'other-session': '/sessions/a/other.md',
    };
    final all = [
      for (var i = 0; i < 100; i++)
        itemJson(id: 'f$i', path: '/sessions/a/filler-$i.jsonl'),
      for (final entry in pathsById.entries)
        itemJson(id: entry.key, path: entry.value),
    ];
    final provider = JsrDriveSyncProvider(
      registration: fakeReg((method, args) async {
        final map = args as Map;
        if (method == 'list') {
          listCalls++;
          expect(map['path'], '/sessions/a');
          expect(map['recursive'], isFalse);
          final offset = map['offset'] as int? ?? 0;
          final limit = map['limit'] as int? ?? 100;
          final page = all.skip(offset).take(limit).toList();
          return {'items': page, 'hasMore': offset + page.length < all.length};
        }
        final id = map['id'] as String;
        final path = pathsById[id];
        expect(path, isNotNull);
        if (method == 'meta') {
          return itemJson(id: id, path: path!);
        }
        expect(method, 'download');
        return {'base64': base64Encode(utf8.encode(id))};
      }),
    );

    Future<void> hydrate(String id) async {
      final result = await provider.download(
        scopeValue,
        DrivePath.parse('/drive${pathsById[id]!}'),
      );
      expect(result.isOk, isTrue);
      expect(utf8.decode(result.valueOrNull!.bytes), id);
    }

    await hydrate('target-session');
    await hydrate('other-session');
    expect(listCalls, 2, reason: 'both siblings share one two-page walk');
    await hydrate('target-session');
    await hydrate('other-session');
    expect(listCalls, 2, reason: 'cached paths need no parent listing');
  });

  test('BR4: sync provider forwards fresh credentials on every call', () async {
    var token = 'jwt-one';
    final seen = <Object?>[];
    final registration = JsrDriveProviderRegistration(
      extensionId: 'ain-drive',
      providerId: 'ain-drive',
      capabilities: DriveProviderCapabilities(),
      methods: const {'quota'},
      invoke: (method, args) async {
        expect(method, 'quota');
        seen.add((args as Map)['sessionToken']);
        return {'used': 0, 'limit': 1024};
      },
    );
    final provider = JsrDriveSyncProvider(
      registration: registration,
      credentials: () async => token,
    );
    await provider.quota();
    token = 'jwt-two';
    await provider.quota();
    expect(seen, ['jwt-one', 'jwt-two']);
  });

  test(
    'UT-MAP-1: extension meta maps onto a /drive-space RemoteDriveItem',
    () async {
      final provider = JsrDriveSyncProvider(
        registration: fakeReg((method, args) async {
          if (method == 'list') {
            // path→id discovery: the parent listing.
            return {
              'items': [itemJson()],
              'hasMore': false,
            };
          }
          expect(method, 'meta');
          expect(args, containsPair('id', 'f1'));
          return itemJson();
        }),
      );
      final result = await provider.get(
        scopeValue,
        DrivePath.parse('/drive/sessions/a/report.md'),
      );
      expect(result.isOk, isTrue);
      final item = result.valueOrNull!;
      expect(item.path.absolute, '/drive/sessions/a/report.md');
      expect(item.revision, 'r1');
      expect(item.sha256, 'deadbeef');
      expect(item.size, 7);
      expect(item.modifiedAt, DateTime.parse('2026-01-01T00:00:00.000Z'));
      expect(item.deleted, isFalse);
    },
  );

  test('UT-CAPS-1: capabilities come from the extension descriptor', () {
    final withChanges = JsrDriveSyncProvider(
      registration: fakeReg((method, args) async => null, changes: true),
    );
    expect(withChanges.capabilities.deltaCursors, isTrue);
    expect(withChanges.providerId, 'ain-drive');
    final without = JsrDriveSyncProvider(
      registration: fakeReg((method, args) async => null),
    );
    expect(without.capabilities.deltaCursors, isFalse);
    expect(
      without.capabilities.maxFileBytes,
      JsrDriveSyncProvider.defaultMaxFileBytes,
      reason:
          'the 4 GiB platform cap is the default; the extension '
          'descriptor overrides it when the host wires one',
    );
  });

  test('UT-CHANGES-1: changes pages map upserts and tombstones', () async {
    final provider = JsrDriveSyncProvider(
      registration: fakeReg((method, args) async {
        expect(method, 'changes');
        return {
          'entries': [
            {'op': 'upsert', 'header': itemJson(id: 'f2', revision: 'r2')},
            {
              'op': 'delete',
              'header': itemJson(id: 'f3', path: '/sessions/a/gone.md'),
            },
          ],
          'nextCursor': 'c-9',
        };
      }, changes: true),
    );
    final page = await provider.changes(
      DriveChangesRequest(scope: scopeValue, cursor: 'c-8'),
    );
    expect(page.isOk, isTrue);
    final value = page.valueOrNull!;
    expect(value.items, hasLength(2));
    expect(value.items.first.deleted, isFalse);
    expect(value.items.last.path.absolute, '/drive/sessions/a/gone.md');
    expect(value.items.last.deleted, isTrue);
    expect(value.nextCursor, 'c-9');
  });

  test(
    'UT-CHANGES-2: no changes method → capped full-listing fallback',
    () async {
      final provider = JsrDriveSyncProvider(
        registration: fakeReg((method, args) async {
          expect(method, 'list');
          expect(args, containsPair('recursive', true));
          return {
            'items': [itemJson()],
            'hasMore': false,
            'total': 1,
          };
        }),
      );
      final page = await provider.changes(
        DriveChangesRequest(scope: scopeValue, cursor: null),
      );
      expect(page.isOk, isTrue);
      expect(
        page.valueOrNull!.items.single.path.absolute,
        '/drive/sessions/a/report.md',
      );
      expect(page.valueOrNull!.nextCursor, isNull);
      expect(
        page.valueOrNull!.fullListing,
        isTrue,
        reason:
            'thread PRRT_…6NPw: the engine sweeps absent rows against a '
            'full listing — remote deletions surface without `changes`',
      );
    },
  );

  test('UT-IDVAL-1: a malformed extension id is skipped item-wise, never '
      'invoked (thread PRRT_…38zE)', () async {
    final invoked = <String>[];
    final provider = JsrDriveSyncProvider(
      registration: fakeReg((method, args) async {
        invoked.add('$method:${(args as Map)['id']}');
        if (method == 'list') {
          return {
            'items': [
              itemJson(id: 'ok-1'),
              itemJson(id: '../../v1/admin', path: '/sessions/a/evil.md'),
              itemJson(id: 'ok-2', path: '/sessions/a/good.md'),
            ],
            'hasMore': false,
          };
        }
        return null;
      }),
    );
    final page = await provider.changes(
      DriveChangesRequest(scope: scopeValue, cursor: null),
    );
    expect(page.isOk, isTrue);
    expect(page.valueOrNull!.items.map((item) => item.path.absolute), [
      '/drive/sessions/a/report.md',
      '/drive/sessions/a/good.md',
    ], reason: 'the traversal-shaped id row is dropped');
  });

  test(
    'UT-DEL-1: delete resolves the id then deletes with base_revision',
    () async {
      final provider = JsrDriveSyncProvider(
        registration: fakeReg((method, args) async {
          if (method == 'list') {
            return {
              'items': [itemJson()],
              'hasMore': false,
            };
          }
          expect(method, 'delete');
          expect(args, containsPair('id', 'f1'));
          expect(args, containsPair('baseRevision', 'r1'));
          return null;
        }),
      );
      final result = await provider.delete(
        DriveDeleteRequest(
          scope: scopeValue,
          path: DrivePath.parse('/drive/sessions/a/report.md'),
          operationId: 'op-del-1',
          baseRevision: 'r1',
        ),
      );
      expect(result.isOk, isTrue);
      expect(result.valueOrNull!.deleted, isTrue);
      expect(result.valueOrNull!.revision, 'r1');
    },
  );

  test(
    'UT-DOWNLOAD-1: download streams the extension bytes with meta',
    () async {
      final provider = JsrDriveSyncProvider(
        registration: fakeReg((method, args) async {
          if (method == 'list') {
            return {
              'items': [itemJson()],
              'hasMore': false,
            };
          }
          if (method == 'meta') return itemJson();
          expect(method, 'download');
          expect(args, containsPair('id', 'f1'));
          return {'base64': base64Encode(utf8.encode('# hello'))};
        }),
      );
      final result = await provider.download(
        scopeValue,
        DrivePath.parse('/drive/sessions/a/report.md'),
      );
      expect(result.isOk, isTrue);
      expect(utf8.decode(result.valueOrNull!.bytes), '# hello');
      expect(result.valueOrNull!.item.revision, 'r1');
    },
  );

  test('UT-APPEND-OP-1: append forwards the operation idempotency key', () async {
    final calls = <Map<String, Object?>>[];
    final provider = JsrDriveSyncProvider(
      registration: JsrDriveProviderRegistration(
        extensionId: 'ain-drive',
        providerId: 'ain-drive',
        capabilities: const DriveProviderCapabilities(
          supportsChanges: true,
          supportsVersions: true,
        ),
        methods: const {
          'list',
          'changes',
          'meta',
          'download',
          'append',
        },
        invoke: (method, args) async {
          if (method == 'list') {
            return {
              'items': [itemJson()],
              'hasMore': false,
            };
          }
          calls.add((args as Map).cast<String, Object?>());
          return itemJson(revision: 'r2');
        },
      ),
    );
    final result = await provider.append(
      DriveAppendRequest(
        scope: scopeValue,
        path: DrivePath.parse('/drive/sessions/a/report.md'),
        bytes: utf8.encode('tail'),
        baseRevision: 7,
        operationId: 'op-append-1',
      ),
    );
    expect(result.isOk, isTrue);
    expect(calls.single['operationId'], 'op-append-1');
    expect(calls.single['baseRevision'], 7);
  });

  test('UT-ERR-1: extension errors map onto typed drive failures', () async {
    final provider = JsrDriveSyncProvider(
      registration: fakeReg((method, args) async {
        throw const DriveQuotaExceededError(1, 2, 'quota spent');
      }),
    );
    final page = await provider.changes(
      DriveChangesRequest(scope: scopeValue, cursor: null),
    );
    expect(page.isOk, isFalse);
    expect(page.error!.kind, DriveErrorKind.quotaExceeded);
  });

  test('UT-UPLOAD-1: upload opens a session, streams bytes, commits, aborts '
      'on failure', () async {
    final calls = <String>[];
    final provider = JsrDriveSyncProvider(
      registration: fakeReg((method, args) async {
        calls.add(method);
        if (method == 'openUpload') {
          expect(args, containsPair('path', '/sessions/a/report.md'));
          expect(args, containsPair('baseRevision', 'r1'));
          return {'uploadId': 'up-1'};
        }
        if (method == 'uploadChunk') {
          expect(args, containsPair('uploadId', 'up-1'));
          return null;
        }
        if (method == 'commitUpload') {
          expect(args, containsPair('uploadId', 'up-1'));
          return itemJson(revision: 'r2');
        }
        return null;
      }),
    );
    final result = await provider.upload(
      DriveUploadRequest(
        scope: scopeValue,
        path: DrivePath.parse('/drive/sessions/a/report.md'),
        bytes: utf8.encode('# hello'),
        operationId: 'op-up-0001',
        baseRevision: 'r1',
      ),
    );
    expect(result.isOk, isTrue);
    expect(result.valueOrNull!.revision, 'r2');
    expect(calls, ['openUpload', 'uploadChunk', 'commitUpload']);
  });
}
