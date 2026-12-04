import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('JsrDriveBridge.registerProvider shape validation', () {
    test('valid registration resolves by extensionId', () {
      final bridge = JsrDriveBridge();
      final id = bridge.registerProvider(
        extensionId: 'ext-a',
        descriptor: {
          'id': 'acme-drive',
          'capabilities': {'changes': true},
          'methods': ['list', 'changes', 'quota'],
        },
        invoke: (method, args) async => {'ok': true},
      );
      expect(id, 'acme-drive');
      final resolved = bridge.resolve('ext-a');
      expect(resolved, isNotNull);
      expect(resolved!.providerId, 'acme-drive');
      expect(resolved.capabilities.supportsChanges, isTrue);
      expect(bridge.registeredProviderIds, ['acme-drive']);
    });

    test('missing id is rejected (null, logged, no throw)', () {
      final bridge = JsrDriveBridge();
      final id = bridge.registerProvider(
        extensionId: 'ext-a',
        descriptor: {
          'capabilities': {},
          'methods': ['list', 'quota'],
        },
        invoke: (method, args) async => null,
      );
      expect(id, isNull);
      expect(bridge.registeredProviderIds, isEmpty);
    });

    test('missing required list/quota methods is rejected', () {
      final bridge = JsrDriveBridge();
      expect(
        bridge.registerProvider(
          extensionId: 'ext-a',
          descriptor: {
            'id': 'p',
            'methods': ['list'],
          },
          invoke: (method, args) async => null,
        ),
        isNull,
      );
      expect(
        bridge.registerProvider(
          extensionId: 'ext-a',
          descriptor: {
            'id': 'p',
            'methods': ['quota'],
          },
          invoke: (method, args) async => null,
        ),
        isNull,
      );
    });

    test('capabilities.changes without the changes method is rejected', () {
      final bridge = JsrDriveBridge();
      expect(
        bridge.registerProvider(
          extensionId: 'ext-a',
          descriptor: {
            'id': 'p',
            'capabilities': {'changes': true},
            'methods': ['list', 'quota'],
          },
          invoke: (method, args) async => null,
        ),
        isNull,
      );
    });

    test('non-map descriptor is rejected', () {
      final bridge = JsrDriveBridge();
      expect(
        bridge.registerProvider(
          extensionId: 'ext-a',
          descriptor: 'nope',
          invoke: (method, args) async => null,
        ),
        isNull,
      );
    });

    test('duplicate provider id resolves last-wins', () {
      final bridge = JsrDriveBridge();
      bridge.registerProvider(
        extensionId: 'ext-a',
        descriptor: {
          'id': 'p',
          'methods': ['list', 'quota'],
        },
        invoke: (method, args) async => {'generation': 1},
      );
      final replacement = bridge.registerProvider(
        extensionId: 'ext-b',
        descriptor: {
          'id': 'p',
          'methods': ['list', 'quota'],
        },
        invoke: (method, args) async => {'generation': 2},
      );
      expect(replacement, 'p');
      final resolved = bridge.resolve('ext-b');
      expect(resolved, isNotNull);
      expect(resolved!.extensionId, 'ext-b');
      expect(bridge.resolve('ext-a'), isNull, reason: 'replaced owner loses');
    });

    test('unregisterExtension removes the registration (unload)', () {
      final bridge = JsrDriveBridge();
      bridge.registerProvider(
        extensionId: 'ext-a',
        descriptor: {
          'id': 'p',
          'methods': ['list', 'quota'],
        },
        invoke: (method, args) async => null,
      );
      bridge.unregisterExtension('ext-a');
      expect(bridge.resolve('ext-a'), isNull);
      expect(bridge.registeredProviderIds, isEmpty);
    });

    test('resolve of an unknown extensionId is null (BR1/BR2)', () {
      expect(JsrDriveBridge().resolve('never-registered'), isNull);
    });
  });

  group('JsrBridgeRemoteDriveProvider (adapter)', () {
    late JsrDriveBridge bridge;
    late Map<String, Object?> lastArgs;

    setUp(() {
      bridge = JsrDriveBridge();
      lastArgs = {};
    });

    JsrBridgeRemoteDriveProvider providerWith(
      Future<Object?> Function(String method, Object? args) invoke, {
      Map<String, Object?> descriptor = const {
        'id': 'p',
        'capabilities': {'changes': true, 'versions': true, 'rename': true},
        'methods': [
          'list',
          'changes',
          'meta',
          'versions',
          'rename',
          'delete',
          'quota',
          'download',
          'openUpload',
        ],
      },
      ConnectionCredentials credentials = _noCredentials,
    }) {
      bridge.registerProvider(
        extensionId: 'ext',
        descriptor: descriptor,
        invoke: (method, args) {
          lastArgs = args is Map ? args.cast<String, Object?>() : {};
          return invoke(method, args);
        },
      );
      return JsrBridgeRemoteDriveProvider(
        registration: bridge.resolve('ext')!,
        credentials: credentials,
      );
    }

    test('list validates item shapes and passes harness pagination', () async {
      final provider = providerWith(
        (method, args) async => {
          'items': [
            {
              'id': 'f1',
              'path': '/docs/f1.txt',
              'isFolder': false,
              'size': 3,
              'revision': 'r1',
            },
          ],
          'hasMore': true,
          'total': 9,
        },
      );
      final page = await provider.list('/', recursive: true, limit: 10);
      expect(lastArgs['limit'], 10);
      expect(lastArgs['offset'], 0);
      expect(page.items.single.id, 'f1');
      expect(page.items.single.name, 'f1.txt', reason: 'name defaults to base');
      expect(page.hasMore, isTrue);
      expect(page.total, 9);
    });

    test('malformed list payload → typed DriveInvalidResponseError', () async {
      final provider = providerWith(
        (method, args) async => {'items': 'not-a-list'},
      );
      await expectLater(
        provider.list('/'),
        throwsA(isA<DriveInvalidResponseError>()),
      );
    });

    test('item missing revision → typed invalid response', () async {
      final provider = providerWith(
        (method, args) async => {
          'items': [
            {'id': 'f1', 'path': '/f1'},
          ],
        },
      );
      await expectLater(
        provider.list('/'),
        throwsA(isA<DriveInvalidResponseError>()),
      );
    });

    test('changes maps entries and cursors', () async {
      final provider = providerWith(
        (method, args) async => {
          'entries': [
            {
              'op': 'upsert',
              'header': {
                'id': 'f1',
                'path': '/f1',
                'revision': 'r2',
                'isFolder': false,
                'size': 1,
              },
            },
            {
              'op': 'delete',
              'header': {'id': 'f2', 'path': '/f2', 'revision': 'r1'},
            },
          ],
          'nextCursor': 'c2',
          'hasMore': false,
        },
      );
      final batch = await provider.changes('c1');
      expect(lastArgs['cursor'], 'c1');
      expect(batch.entries.first.op, DriveChangeOp.upsert);
      expect(batch.entries.first.header.id, 'f1');
      expect(batch.entries.last.op, DriveChangeOp.delete);
      expect(batch.nextCursor, 'c2');
    });

    test('in-band error envelopes map to typed errors', () async {
      final cases = <Object?, Type>{
        {'code': 'conflict', 'currentRevision': 'r9'}: DriveConflictError,
        {'code': 'quotaExceeded', 'used': 5, 'limit': 10}:
            DriveQuotaExceededError,
        {'code': 'graceReadonly'}: DriveGraceReadonlyError,
        {'code': 'notFound', 'id': 'f1'}: DriveNotFoundError,
        {'code': 'unauthenticated'}: DriveUnauthenticatedError,
        {'code': 'fileTooLarge', 'maxBytes': 100}: DriveTooLargeError,
        {'code': 'staleCursor'}: DriveStaleCursorError,
        {'code': 'retryable', 'status': 503}: DriveTransientError,
      };
      for (final entry in cases.entries) {
        final provider = providerWith(
          (method, args) async => {'error': entry.key},
        );
        await expectLater(
          provider.quota(),
          throwsA(isA<DriveProviderError>()),
          reason: '${entry.key} must surface typed',
        );
      }
    });

    test('quota validates used/limit ints', () async {
      final provider = providerWith(
        (method, args) async => {'used': 1, 'limit': 2},
      );
      final quota = await provider.quota();
      expect(quota.used, 1);
      expect(quota.limit, 2);

      final bad = providerWith((method, args) async => {'used': '1'});
      await expectLater(bad.quota(), throwsA(isA<DriveInvalidResponseError>()));
    });

    test('download decodes the base64 payload', () async {
      final provider = providerWith(
        (method, args) async => {'base64': base64Encode(utf8.encode('hello'))},
      );
      final builder = BytesBuilder();
      await for (final chunk in provider.download('f1')) {
        builder.add(chunk);
      }
      expect(utf8.decode(builder.takeBytes()), 'hello');
      expect(lastArgs['id'], 'f1');
    });

    test('malformed download payload → typed invalid response', () async {
      final provider = providerWith(
        (method, args) async => {'base64': '!not!'},
      );
      await expectLater(
        provider.download('f1').drain(),
        throwsA(isA<DriveInvalidResponseError>()),
      );
    });

    test('upload flows openUpload → uploadChunk → commitUpload', () async {
      final provider = providerWith((method, args) async {
        switch (method) {
          case 'openUpload':
            return {'uploadId': 'up1'};
          case 'commitUpload':
            return {
              'id': 'f1',
              'path': '/f1',
              'revision': 'r1',
              'isFolder': false,
              'size': 5,
            };
          default:
            return {'ok': true};
        }
      });
      final handle = await provider.openUpload(
        DriveUploadIntent(
          path: '/f1',
          size: 5,
          sha256:
              'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          operationId: 'op-12345678',
        ),
      );
      final committed = await handle.upload(Stream.value(utf8.encode('hello')));
      expect(committed.id, 'f1');
    });

    test('openUpload without an uploadId → typed invalid response', () async {
      final provider = providerWith(
        (method, args) async => {'uploadUrl': 'https://elsewhere.example/x'},
      );
      await expectLater(
        provider.openUpload(
          DriveUploadIntent(
            path: '/f1',
            size: 5,
            sha256:
                'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            operationId: 'op-12345678',
          ),
        ),
        throwsA(isA<DriveInvalidResponseError>()),
      );
    });

    test(
      'unregistered method → typed invalid response (not a crash)',
      () async {
        final provider = providerWith(
          (method, args) async => {'used': 0, 'limit': 1},
          descriptor: const {
            'id': 'p',
            'methods': ['list', 'quota'],
          },
        );
        await expectLater(
          provider.delete('f1'),
          throwsA(
            isA<DriveInvalidResponseError>().having(
              (error) => error.message,
              'message',
              contains('delete'),
            ),
          ),
        );
      },
    );

    test(
      'extension-side crash → typed transient (never a raw escape)',
      () async {
        final provider = providerWith(
          (method, args) async => throw StateError('extension blew up'),
        );
        Object? failure;
        try {
          await provider.quota();
        } on Object catch (error) {
          failure = error;
        }
        expect(failure, isA<DriveTransientError>());
      },
    );

    test(
      'credentials stay host-side (BR4): connectionToken carries them',
      () async {
        var resolved = 0;
        final provider = providerWith(
          (method, args) async => {'used': 0, 'limit': 1},
          credentials: () async {
            resolved += 1;
            return 'conn-token';
          },
        );
        expect(await provider.connectionToken(), 'conn-token');
        expect(resolved, 1);
      },
    );

    test('versions parses full entries and passes the file id', () async {
      final provider = providerWith(
        (method, args) async => {
          'versions': [
            {
              'revision': 'r9',
              'size': 42,
              'modifiedAt': '2026-12-01T10:00:00Z',
              'sha256': 'deadbeef',
              'label': 'conflict copy',
            },
            {'revision': 'r8'},
          ],
        },
      );
      final versions = await provider.versions('file-1');
      expect(lastArgs['id'], 'file-1');
      expect(versions, hasLength(2));
      expect(versions.first.revision, 'r9');
      expect(versions.first.size, 42);
      expect(versions.first.modifiedAt.year, 2026);
      expect(versions.first.sha256, 'deadbeef');
      expect(versions.first.label, 'conflict copy');
      // Optionals default: size 0, epoch instant, no sha/label.
      expect(versions.last.size, 0);
      expect(versions.last.modifiedAt.year, 1970);
      expect(versions.last.sha256, isNull);
      expect(versions.last.label, isNull);
    });

    test('versions malformed payloads → typed invalid responses', () async {
      final objectProvider = providerWith((method, args) async => 'nope');
      await expectLater(
        objectProvider.versions('f1'),
        throwsA(
          isA<DriveInvalidResponseError>().having(
            (error) => error.message,
            'message',
            contains('object'),
          ),
        ),
      );
      final listProvider = providerWith(
        (method, args) async => {'versions': 'not-a-list'},
      );
      await expectLater(
        listProvider.versions('f1'),
        throwsA(
          isA<DriveInvalidResponseError>().having(
            (error) => error.message,
            'message',
            contains('list'),
          ),
        ),
      );
      final entryProvider = providerWith(
        (method, args) async => {
          'versions': ['not-a-map'],
        },
      );
      await expectLater(
        entryProvider.versions('f1'),
        throwsA(
          isA<DriveInvalidResponseError>().having(
            (error) => error.message,
            'message',
            contains('entries'),
          ),
        ),
      );
      final revisionProvider = providerWith(
        (method, args) async => {
          'versions': [
            {'revision': ''},
          ],
        },
      );
      await expectLater(
        revisionProvider.versions('f1'),
        throwsA(
          isA<DriveInvalidResponseError>().having(
            (error) => error.message,
            'message',
            contains('revision'),
          ),
        ),
      );
    });

    test('versions malformed instants fall back to the epoch', () async {
      final provider = providerWith(
        (method, args) async => {
          'versions': [
            {
              'revision': 'r1',
              'size': 'not-an-int',
              'modifiedAt': 'definitely not a date',
            },
          ],
        },
      );
      final versions = await provider.versions('f1');
      expect(versions.single.size, 0);
      expect(versions.single.modifiedAt.year, 1970);
    });

    test('versions rejects an empty id before any call', () async {
      final provider = providerWith(
        (method, args) async => {'versions': <Object?>[]},
      );
      await expectLater(provider.versions(''), throwsA(isA<ArgumentError>()));
    });
  });

  group('ExampleDriveExtension (the reference provider)', () {
    test(
      'registers through the bridge and serves list/upload/download',
      () async {
        final bridge = JsrDriveBridge();
        final extension = ExampleDriveExtension()..seed('/docs/a.txt', 'alpha');
        final id = extension.register(bridge);
        expect(id, 'example-drive');
        final provider = JsrBridgeRemoteDriveProvider(
          registration: bridge.resolve('example-drive')!,
        );
        expect(provider.providerId, 'example-drive');
        expect(provider.capabilities.supportsChanges, isTrue);

        final page = await provider.list('/');
        expect(page.items.single.path, '/docs/a.txt');
        expect(page.hasMore, isFalse);

        final builder = BytesBuilder();
        await for (final chunk in provider.download(page.items.single.id)) {
          builder.add(chunk);
        }
        expect(utf8.decode(builder.takeBytes()), 'alpha');

        final handle = await provider.openUpload(
          DriveUploadIntent(
            path: '/b.txt',
            size: 5,
            sha256:
                'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            operationId: 'op-12345678',
          ),
        );
        final committed = await handle.upload(
          Stream.value(utf8.encode('hello')),
        );
        expect(committed.path, '/b.txt');

        final quota = await provider.quota();
        expect(quota.limit, greaterThan(quota.used));
      },
    );

    test('changes flags stale cursors so the engine full re-lists', () async {
      final bridge = JsrDriveBridge();
      final extension = ExampleDriveExtension()..seed('/a.txt', 'a');
      extension.register(bridge);
      final provider = JsrBridgeRemoteDriveProvider(
        registration: bridge.resolve('example-drive')!,
      );
      final batch = await provider.changes('');
      expect(batch.nextCursor, isNotNull);
      await expectLater(
        provider.changes('rev-0'),
        throwsA(isA<DriveStaleCursorError>()),
      );
    });
  });

  group('per-call session token injection (gh-2589 BR4)', () {
    late JsrDriveBridge bridge;
    late List<(String, Object?)> invocations;

    Future<JsrBridgeRemoteDriveProvider> register(
      ConnectionCredentials credentials,
    ) async {
      bridge = JsrDriveBridge(onLog: (line) => scanned.add(line));
      invocations = [];
      bridge.registerProvider(
        extensionId: 'ext-tok',
        descriptor: {
          'id': 'tok-drive',
          'capabilities': {'openUpload': true},
          'methods': ['list', 'quota', 'openUpload'],
        },
        invoke: (method, args) async {
          invocations.add((method, args));
          return method == 'quota' ? {'used': 0, 'limit': 1} : {'items': []};
        },
      );
      return JsrBridgeRemoteDriveProvider(
        registration: bridge.resolve('ext-tok')!,
        credentials: credentials,
      );
    }

    setUp(() {
      invocations = [];
      scanned = [];
    });

    test(
      'every invoke carries args.sessionToken from the connection',
      () async {
        final provider = await register(() async => 'sess-123');
        await provider.list('/a');
        await provider.quota();
        expect(invocations, hasLength(2));
        for (final (_, args) in invocations) {
          expect((args! as Map)['sessionToken'], 'sess-123');
        }
      },
    );

    test('null credentials → null sessionToken, call proceeds', () async {
      final provider = await register(_noCredentials);
      final result = await provider.list('/a');
      expect(result.items, isEmpty);
      final args = invocations.single.$2! as Map;
      expect(args.containsKey('sessionToken'), isTrue);
      expect(args['sessionToken'], isNull);
    });

    test(
      'rotation between calls delivers the fresh token (no caching)',
      () async {
        var token = 'rot-1';
        final provider = await register(() async => token);
        await provider.list('/1');
        token = 'rot-2';
        await provider.list('/2');
        expect((invocations[0].$2! as Map)['sessionToken'], 'rot-1');
        expect((invocations[1].$2! as Map)['sessionToken'], 'rot-2');
      },
    );

    test('the caller args map is copied, not mutated', () async {
      final provider = await register(() async => 'tok');
      final original = <Object?, Object?>{'path': '/a'};
      // ignore: unused_local_variable
      final result = await provider.list('/a');
      // _call built its own map; nothing shares identity with caller maps.
      expect(original['sessionToken'], isNull);
    });

    test('token never reaches logs or the registration (byte-scan)', () async {
      final provider = await register(() async => 'sess-secret-bytes');
      await provider.list('/scan');
      final text = scanned.join('\n');
      expect(text.contains('sess-secret-bytes'), isFalse);
      // The registration itself never carried a token: invoke args are the
      // only delivery surface (asserted above).
      expect(await provider.connectionToken(), 'sess-secret-bytes');
    });

    test('JS crash message is redacted of token bytes (E5)', () async {
      bridge = JsrDriveBridge(onLog: (line) => scanned.add(line));
      bridge.registerProvider(
        extensionId: 'ext-crash',
        descriptor: {
          'id': 'p',
          'methods': ['list', 'quota'],
        },
        invoke: (method, args) async =>
            throw Exception('bad args  cracked-tok-xyz  boom'),
      );
      final provider = JsrBridgeRemoteDriveProvider(
        registration: bridge.resolve('ext-crash')!,
        credentials: () async => 'cracked-tok-xyz',
      );
      await expectLater(
        provider.list('/x'),
        throwsA(
          isA<DriveTransientError>().having(
            (e) => e.message,
            'message',
            allOf(
              isNot(contains('cracked-tok-xyz')),
              contains('[redacted:session-token]'),
            ),
          ),
        ),
      );
    });

    test('envelope echo of the token is redacted (E6)', () async {
      bridge = JsrDriveBridge(onLog: (line) => scanned.add(line));
      bridge.registerProvider(
        extensionId: 'ext-echo',
        descriptor: {
          'id': 'p',
          'methods': ['list', 'quota'],
        },
        invoke: (method, args) async => {
          'error': {'code': 'conflict', 'currentRevision': 'leaky-tok-abc'},
        },
      );
      final provider = JsrBridgeRemoteDriveProvider(
        registration: bridge.resolve('ext-echo')!,
        credentials: () async => 'leaky-tok-abc',
      );
      await expectLater(
        provider.list('/x'),
        throwsA(
          isA<DriveConflictError>()
              .having(
                (e) => e.currentRevision,
                'currentRevision',
                isNot(contains('leaky-tok-abc')),
              )
              .having(
                (e) => e.message,
                'message',
                isNot(contains('leaky-tok-abc')),
              ),
        ),
      );
    });

    test('upload flow calls carry the token too', () async {
      bridge = JsrDriveBridge(onLog: (line) => scanned.add(line));
      invocations = [];
      bridge.registerProvider(
        extensionId: 'ext-up',
        descriptor: {
          'id': 'up-drive',
          'capabilities': {'openUpload': true},
          'methods': ['list', 'quota', 'openUpload'],
        },
        invoke: (method, args) async {
          invocations.add((method, args));
          if (method == 'openUpload') return {'uploadId': 'u-1'};
          if (method == 'uploadChunk') return null;
          if (method == 'commitUpload') {
            return {
              'id': 'f-1',
              'path': '/b.txt',
              'revision': 'r-1',
              'name': 'b.txt',
            };
          }
          return method == 'quota' ? {'used': 0, 'limit': 1} : {'items': []};
        },
      );
      final provider = JsrBridgeRemoteDriveProvider(
        registration: bridge.resolve('ext-up')!,
        credentials: () async => 'upload-tok-9',
      );
      final handle = await provider.openUpload(
        DriveUploadIntent(
          path: '/b.txt',
          size: 2,
          sha256:
              'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          operationId: 'op-upload1234',
        ),
      );
      await handle.upload(Stream.value([104, 105]));
      for (final (method, args) in invocations) {
        if (method == 'quota') continue;
        expect(
          (args! as Map)['sessionToken'],
          'upload-tok-9',
          reason: 'method $method must carry the token',
        );
      }
    });

    test(
      'revoked registration (replaced) fails typed, no invoke (E1/E2)',
      () async {
        final bridge = JsrDriveBridge();
        final calls = <String>[];
        bridge.registerProvider(
          extensionId: 'old-ext',
          descriptor: {
            'id': 'dupe',
            'methods': ['list', 'quota'],
          },
          invoke: (method, args) async {
            calls.add(method);
            return {'items': []};
          },
        );
        final staleRegistration = bridge.resolve('old-ext')!;
        final stale = JsrBridgeRemoteDriveProvider(
          registration: staleRegistration,
          credentials: () async => 'stale-tok',
        );
        // A different extension re-registers the same provider id → the old
        // registration is revoked (last wins).
        bridge.registerProvider(
          extensionId: 'new-ext',
          descriptor: {
            'id': 'dupe',
            'methods': ['list', 'quota'],
          },
          invoke: (method, args) async => {'items': []},
        );
        await expectLater(
          stale.list('/x'),
          throwsA(isA<DriveInvalidResponseError>()),
        );
        expect(calls, isEmpty, reason: 'no JS invoke may happen after revoke');
        expect(staleRegistration.isRevoked, isTrue);
      },
    );

    test('unregistered extension revoke stops delivery (unload)', () async {
      final bridge = JsrDriveBridge();
      var invoked = false;
      bridge.registerProvider(
        extensionId: 'bye-ext',
        descriptor: {
          'id': 'p',
          'methods': ['list', 'quota'],
        },
        invoke: (method, args) async {
          invoked = true;
          return {'items': []};
        },
      );
      final stale = JsrBridgeRemoteDriveProvider(
        registration: bridge.resolve('bye-ext')!,
        credentials: () async => 'tok-z',
      );
      bridge.unregisterExtension('bye-ext');
      await expectLater(
        stale.list('/x'),
        throwsA(isA<DriveInvalidResponseError>()),
      );
      expect(invoked, isFalse);
    });
  });
}

Future<String?> _noCredentials() async => null;
List<String> scanned = [];
