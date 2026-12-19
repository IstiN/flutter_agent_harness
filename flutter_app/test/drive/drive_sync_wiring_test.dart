// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:fa/network/key_wallet.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:fa/services/cloud/drive_sync_wiring.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

/// gh-2631 T4 — the product bootstrap UTs: gating (driveSyncEnabled on/off,
/// platform gate), the whole-sandbox `/` mount, memory-path mapping, the
/// identity fence lifecycle (sign-out = zero network + queued writes;
/// sign-in flushes), registration readiness (missing → stays unwired) and
/// the one-time legacy sandbox migration.
String _jwtOf(Map<String, Object?> claims) {
  final payload = base64Url.encode(utf8.encode(jsonEncode(claims)));
  return 'header.$payload.signature';
}

FaProductConfig _ainProduct({bool flag = true}) => FaProductConfig(
  productId: 'ain',
  displayName: 'AIN',
  authEndpoint: Uri.parse('https://ai-native.cloud'),
  driveConfig: FaDriveConfig.fromJson({
    'provider': 'jsr',
    'extensionId': 'ain-drive',
  }),
  driveSyncConfig: FaDriveSyncConfig.fromJson({
    'endpoint': 'https://ai-native.cloud',
  }),
  featureFlags: {if (flag) 'driveSync'},
);

/// Registers a fake `ain-drive` provider descriptor on a real bridge —
/// the same shape the JS extension registers at trust time.
JsrDriveBridge _bridgeWithRegistration({
  Future<Object?> Function(String, Object?)? invoke,
}) {
  final bridge = JsrDriveBridge();
  bridge.registerProvider(
    extensionId: 'ain-drive',
    descriptor: {
      'id': 'ain-drive',
      'capabilities': {'changes': false, 'versions': false},
      'methods': ['list', 'quota', 'meta', 'download', 'openUpload', 'delete'],
    },
    invoke:
        invoke ??
        (method, args) async => throw StateError('no jsr runtime in UT'),
  );
  return bridge;
}

void main() {
  const identity = CloudIdentity(
    tenantId: 'ai-native.cloud',
    subject: 'user-123',
    deviceId: 'device-ut',
    authGeneration: 1,
  );

  test('UT-WIRE-GATE-1: stock Fa never wraps the sandbox', () {
    final env = MemoryExecutionEnv();
    expect(DriveSyncWiring.wrapIfNeeded(FaProductConfig.stock, env), isNull);
  });

  test('UT-WIRE-GATE-2: the driveSync block without the flag stays off', () {
    final env = MemoryExecutionEnv();
    expect(DriveSyncWiring.wrapIfNeeded(_ainProduct(flag: false), env), isNull);
  });

  test('UT-WIRE-GATE-3: an unsupported platform never wraps', () {
    final env = MemoryExecutionEnv();
    expect(
      DriveSyncWiring.wrapIfNeeded(
        _ainProduct(),
        env,
        platformSupported: () => false,
      ),
      isNull,
    );
  });

  test(
    'UT-WIRE-GATE-4: an enabled product wraps the WHOLE sandbox (/)',
    () async {
      final env = MemoryExecutionEnv();
      final wrapped = DriveSyncWiring.wrapIfNeeded(
        _ainProduct(),
        env,
        platformSupported: () => true,
      );
      expect(wrapped, isNotNull);
      // R2: the decorator is an unwired passthrough until start() wires it.
      final exists = await wrapped!.exists('/x');
      expect(exists.getOrThrow(), isFalse);
    },
  );

  test('start shares one initial-pull future with session restore', () async {
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _ainProduct(),
      inner,
      platformSupported: () => true,
    )!;
    final wiring = DriveSyncWiring(
      productConfig: _ainProduct(),
      innerEnv: inner,
      syncEnv: wrapped,
      driveBridge: _bridgeWithRegistration(),
      platformSupported: () => true,
      storeFactory: MemoryDriveSyncStore.new,
      identityResolver: () async => identity,
      deviceId: 'device-ut',
    );
    final first = wiring.start();
    final second = wiring.start();
    expect(identical(first, second), isTrue);
    await Future.wait([first, second]);
    expect(wiring.controller, isNotNull);
    wiring.dispose();
  });

  test(
    'UT-WIRE-MAP-1: /memory/x maps to /drive/memory/x on the wired env',
    () async {
      final inner = MemoryExecutionEnv();
      final wrapped = DriveSyncWiring.wrapIfNeeded(
        _ainProduct(),
        inner,
        platformSupported: () => true,
      )!;
      final wiring = DriveSyncWiring(
        productConfig: _ainProduct(),
        innerEnv: inner,
        syncEnv: wrapped,
        driveBridge: _bridgeWithRegistration(),
        platformSupported: () => true,
        storeFactory: MemoryDriveSyncStore.new,
        identityResolver: () async => identity,
        deviceId: 'device-ut',
      );
      await wiring.start();
      expect(wiring.controller, isNotNull);

      await wrapped.writeFile('/memory/notes.md', 'remember');
      final controller = wiring.controller!;
      final pending = await controller.engine.store.load(
        controller.scope.mountKey,
      );
      expect(pending.pending.single.path.absolute, '/drive/memory/notes.md');
      // The bytes physically live at the mapped inner path.
      expect(
        (await inner.exists('/drive/memory/notes.md')).getOrThrow(),
        isTrue,
      );
      // The unwired namespace (/memory/...) is virtual-only.
      expect((await inner.exists('/memory/notes.md')).getOrThrow(), isFalse);
      wiring.dispose();
    },
  );

  test('UT-WIRE-ID-1: the JWT sub claim resolves the identity; an email '
      'sub resolves that exact subject, opaque token stays signed out '
      '(gh-2657 R1)', () {
    final good = DriveSyncWiring.resolveDriveIdentity(
      jwt: _jwtOf({'sub': 'user-123', 'email': 'x@y.z'}),
      tenantId: 'ai-native.cloud',
      deviceId: 'd1',
      nextGeneration: () => 1,
    );
    expect(good?.subject, 'user-123');
    expect(good?.tenantId, 'ai-native.cloud');
    expect(good?.deviceId, 'd1');

    // The subject is opaque: an email-shaped sub (what AIN signs) must
    // resolve to a CloudIdentity carrying that exact raw subject — the
    // platform drive API keys tenancy on it, so no rewriting/hashing.
    final email = DriveSyncWiring.resolveDriveIdentity(
      jwt: _jwtOf({'sub': 'x@y.z'}),
      tenantId: 't',
      deviceId: 'd1',
      nextGeneration: () => 1,
    );
    expect(email?.subject, 'x@y.z');

    expect(
      DriveSyncWiring.resolveDriveIdentity(
        jwt: _jwtOf({'sub': 'bad\u0007sub'}),
        tenantId: 't',
        deviceId: 'd1',
        nextGeneration: () => 1,
      ),
      isNull,
      reason: 'control characters never resolve',
    );
    expect(
      DriveSyncWiring.resolveDriveIdentity(
        jwt: 'opaque-bearer-token',
        tenantId: 't',
        deviceId: 'd1',
        nextGeneration: () => 1,
      ),
      isNull,
    );
  });

  test(
    'UT-WIRE-LIFE-1: sign-out keeps capture armed under the last fence '
    '(zero network); sign-in re-fences and flushes the queued write',
    () async {
      final inner = MemoryExecutionEnv();
      final wrapped = DriveSyncWiring.wrapIfNeeded(
        _ainProduct(),
        inner,
        platformSupported: () => true,
      )!;
      final calls = <String>[];
      CloudIdentity? current = identity;
      final wiring = DriveSyncWiring(
        productConfig: _ainProduct(),
        innerEnv: inner,
        syncEnv: wrapped,
        driveBridge: _bridgeWithRegistration(
          invoke: (method, args) async {
            calls.add(method);
            switch (method) {
              case 'openUpload':
                return {'uploadId': 'up-1'};
              case 'commitUpload':
                return {
                  'id': 'i1',
                  'path': '/drive/memory/after-signout.md',
                  'revision': 'r1',
                  'size': 6,
                };
              case 'list':
                return {'items': []};
            }
            return null;
          },
        ),
        platformSupported: () => true,
        storeFactory: MemoryDriveSyncStore.new,
        identityResolver: () async => current,
        deviceId: 'device-ut',
      );
      await wiring.start();
      final controller = wiring.controller!;
      expect(controller.signedOut, isFalse);

      // Sign out through the REAL flow: the controller pauses ALL network
      // (localOnly) while the decorator stays armed under the LAST fence.
      final networkCallsBefore = calls.length;
      current = null;
      await wiring.notifyIdentityChanged();
      expect(controller.signedOut, isTrue);

      // A signed-out write IS captured into the queue (zero network): the
      // bytes land at the mapped inner path and the op waits under the old
      // fence. The decorator must NOT degrade to a passthrough here —
      // signed-out writes would never sync (gh-2631 review PRRT_…D24y).
      await wrapped.writeFile('/memory/after-signout.md', 'queued');
      expect(
        (await inner.exists('/drive/memory/after-signout.md')).getOrThrow(),
        isTrue,
        reason: 'capture stays armed under the last fence',
      );
      final queued = await controller.engine.store.load(
        controller.scope.mountKey,
      );
      expect(
        queued.pending.any(
          (op) => op.path.absolute == '/drive/memory/after-signout.md',
        ),
        isTrue,
      );
      expect(
        calls.length,
        networkCallsBefore,
        reason: 'AC4: sign-out is zero network — capture is local-only',
      );

      // Sign back in: the wiring rebuilds the stack, re-fences the queue
      // under the sign-in generation and flushes (AC4).
      current = identity;
      await wiring.notifyIdentityChanged();
      final rewired = wiring.controller!;
      expect(rewired.signedOut, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final flushed = await rewired.engine.store.load(rewired.scope.mountKey);
      expect(
        flushed.pending.any(
          (op) => op.path.absolute == '/drive/memory/after-signout.md',
        ),
        isFalse,
        reason: 'AC4: queued writes flush after sign-in',
      );
      expect(
        calls.where((m) => m == 'commitUpload'),
        isNotEmpty,
        reason: 'the queued bytes reached the provider after sign-in',
      );
      wiring.dispose();
    },
  );

  test('UT-WIRE-READY-1: a missing drive registration keeps the wiring off '
      'without crashing', () async {
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _ainProduct(),
      inner,
      platformSupported: () => true,
    )!;
    final wiring = DriveSyncWiring(
      productConfig: _ainProduct(),
      innerEnv: inner,
      syncEnv: wrapped,
      driveBridge: JsrDriveBridge(), // no registration ever lands
      platformSupported: () => true,
      storeFactory: MemoryDriveSyncStore.new,
      identityResolver: () async => identity,
      registrationPoll: const Duration(milliseconds: 5),
      registrationTimeout: const Duration(milliseconds: 40),
      deviceId: 'device-ut',
    );
    await wiring.start();
    expect(wiring.controller, isNull);
    // The decorator stays a pure passthrough.
    await wrapped.writeFile('/x.txt', 'local');
    expect((await inner.exists('/x.txt')).getOrThrow(), isTrue);
    wiring.dispose();
  });

  test(
    'UT-WIRE-MIGRATE-1: a pre-drive sandbox migrates into /drive once',
    () async {
      final inner = MemoryExecutionEnv();
      await inner.writeFile('/sessions/a.md', 'legacy session');
      await inner.writeFile('/memory/notes.md', 'legacy memory');
      final wrapped = DriveSyncWiring.wrapIfNeeded(
        _ainProduct(),
        inner,
        platformSupported: () => true,
      )!;
      final wiring = DriveSyncWiring(
        productConfig: _ainProduct(),
        innerEnv: inner,
        syncEnv: wrapped,
        driveBridge: _bridgeWithRegistration(),
        platformSupported: () => true,
        storeFactory: MemoryDriveSyncStore.new,
        identityResolver: () async => identity,
        deviceId: 'device-ut',
      );
      await wiring.start();
      expect((await inner.exists('/drive/sessions/a.md')).getOrThrow(), isTrue);
      expect(
        (await inner.exists('/drive/memory/notes.md')).getOrThrow(),
        isTrue,
      );
      expect((await inner.exists('/sessions/a.md')).getOrThrow(), isFalse);
      // The controller's identity fence holds the migrated content.
      expect(wiring.controller!.signedOut, isFalse);
      wiring.dispose();
    },
  );

  test('UT-WIRE-CAP-FLUSH-1: a captured write reaches the provider through '
      'the debounce (capture→flush bridge)', () async {
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _ainProduct(),
      inner,
      platformSupported: () => true,
    )!;
    final committed = <String>[];
    final uploadPaths = <String, String>{};
    final wiring = DriveSyncWiring(
      productConfig: _ainProduct(),
      innerEnv: inner,
      syncEnv: wrapped,
      driveBridge: _bridgeWithRegistration(
        invoke: (method, args) async {
          switch (method) {
            case 'openUpload':
              uploadPaths['up-1'] = (args as Map)['path'] as String? ?? '?';
              return {'uploadId': 'up-1'};
            case 'commitUpload':
              final path = uploadPaths[(args as Map)['uploadId']] ?? '?';
              committed.add(path);
              return {'id': 'i1', 'path': path, 'revision': 'r1', 'size': 4};
            case 'list':
              return {'items': []};
          }
          return null;
        },
      ),
      platformSupported: () => true,
      storeFactory: MemoryDriveSyncStore.new,
      identityResolver: () async => identity,
      flushDebounce: const Duration(milliseconds: 10),
      deviceId: 'device-ut',
    );
    await wiring.start();
    expect(wiring.controller, isNotNull);
    // PRRT_…D21P: the capture schedules the flush — without the bridge a
    // captured write sits pending until a manual sync tap.
    await wrapped.writeFile('/memory/captured.md', 'data');
    expect(committed, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    // The extension receives the drive-NAMESPACE-relative path (the
    // provider strips the contract's /drive root before the bridge call).
    expect(committed, ['/memory/captured.md']);
    final snapshot = await wiring.controller!.engine.store.load(
      wiring.controller!.scope.mountKey,
    );
    expect(snapshot.pending, isEmpty);
    wiring.dispose();
  });

  test(
    'UT-WIRE-ADOPT-1: files this device never synced are adopted on wiring',
    () async {
      final inner = MemoryExecutionEnv();
      // Written before the drive existed: the reason a session from last
      // week (and the whole memory store) stayed on one device forever.
      await inner.writeFile('/sessions/old.jsonl', '{"type":"session"}\n');
      await inner.writeFile('/memory/notes.md', 'legacy note');
      await inner.writeFile('/last_connection.json', '{}');
      await inner.writeFile('/sessions/last_active_session.json', '{}');
      final wrapped = DriveSyncWiring.wrapIfNeeded(
        _ainProduct(),
        inner,
        platformSupported: () => true,
      )!;
      final committed = <String>[];
      final uploadPaths = <String, String>{};
      final wiring = DriveSyncWiring(
        productConfig: _ainProduct(),
        innerEnv: inner,
        syncEnv: wrapped,
        driveBridge: _bridgeWithRegistration(
          invoke: (method, args) async {
            switch (method) {
              case 'openUpload':
                uploadPaths['up-adopt'] =
                    (args as Map)['path'] as String? ?? '?';
                return {'uploadId': 'up-adopt'};
              case 'commitUpload':
                final path = uploadPaths[(args as Map)['uploadId']] ?? '?';
                committed.add(path);
                return {'id': 'i1', 'path': path, 'revision': 'r1', 'size': 4};
              case 'list':
                return {'items': []};
            }
            return null;
          },
        ),
        platformSupported: () => true,
        storeFactory: MemoryDriveSyncStore.new,
        identityResolver: () async => identity,
        deviceId: 'device-ut',
      );
      await wiring.start();
      expect(
        committed,
        containsAll(<String>['/sessions/old.jsonl', '/memory/notes.md']),
      );
      expect(committed, isNot(contains('/last_connection.json')));
      expect(committed, isNot(contains('/sessions/last_active_session.json')));
      wiring.dispose();
    },
  );

  test(
    'UT-WIRE-SINGLE-FLIGHT-1: racing triggers build exactly one stack',
    () async {
      final inner = MemoryExecutionEnv();
      final wrapped = DriveSyncWiring.wrapIfNeeded(
        _ainProduct(),
        inner,
        platformSupported: () => true,
      )!;
      final bridge = JsrDriveBridge();
      var storeBuilds = 0;
      final wiring = DriveSyncWiring(
        productConfig: _ainProduct(),
        innerEnv: inner,
        syncEnv: wrapped,
        driveBridge: bridge,
        platformSupported: () => true,
        storeFactory: () {
          storeBuilds++;
          return MemoryDriveSyncStore();
        },
        identityResolver: () async => identity,
        registrationPoll: const Duration(milliseconds: 10),
        registrationTimeout: const Duration(seconds: 3),
        deviceId: 'device-ut',
      );
      // Start BEFORE the registration exists: the single attempt polls.
      final starting = wiring.start();
      // The extension registers mid-poll and three triggers race.
      bridge.registerProvider(
        extensionId: 'ain-drive',
        descriptor: {
          'id': 'ain-drive',
          'capabilities': {'changes': false, 'versions': false},
          'methods': ['list', 'quota', 'meta', 'download', 'openUpload'],
        },
        invoke: (method, args) async => method == 'list' ? {'items': []} : null,
      );
      await Future.wait<void>([
        wiring.notifyIdentityChanged(),
        wiring.notifyIdentityChanged(),
        starting,
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      // PRRT_…D22n: one attempt → one store/engine/controller — the racing
      // triggers shared the in-flight future instead of building N stacks.
      expect(storeBuilds, 1);
      expect(wiring.controller, isNotNull);
      wiring.dispose();
    },
  );

  test('UT-WIRE-QUOTA-1: the wire-time extension quota seeds maxFileBytes '
      'and the binding readiness (R4)', () async {
    var used = 1024;
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _ainProduct(),
      inner,
      platformSupported: () => true,
    )!;
    final wiring = DriveSyncWiring(
      productConfig: _ainProduct(),
      innerEnv: inner,
      syncEnv: wrapped,
      driveBridge: _bridgeWithRegistration(
        invoke: (method, args) async => switch (method) {
          'quota' => {'used': used, 'limit': 524280},
          'list' => {'items': []},
          _ => null,
        },
      ),
      platformSupported: () => true,
      storeFactory: MemoryDriveSyncStore.new,
      identityResolver: () async => identity,
      deviceId: 'device-ut',
    );
    await wiring.start();
    // PRRT_…D26Y: the platform quota drives the upload ceiling and the
    // readiness the surfaces consume — no fabricated plan/quota values.
    expect(wiring.readiness, isNotNull);
    expect(wiring.readiness!.quotaBytes, 524280);
    expect(wiring.readiness!.usedBytes, 1024);
    expect(
      wiring.controller!.engine.provider.capabilities.maxFileBytes,
      524280,
    );
    await wiring.controller!.refresh();
    expect(wiring.controller!.quota!.used, 1024);
    expect(wiring.controller!.quota!.limit, 524280);
    used = 2048;
    await wiring.controller!.pull();
    expect(
      wiring.controller!.quota!.used,
      1024,
      reason: 'an unchanged pull must not call the quota endpoint',
    );
    wiring.dispose();
  });

  test(
    'UT-WIRE-READY-2: the resolved provider reports its readiness level',
    () async {
      final inner = MemoryExecutionEnv();
      final wrapped = DriveSyncWiring.wrapIfNeeded(
        _ainProduct(),
        inner,
        platformSupported: () => true,
      )!;
      final wiring = DriveSyncWiring(
        productConfig: _ainProduct(),
        innerEnv: inner,
        syncEnv: wrapped,
        driveBridge: _bridgeWithRegistration(),
        platformSupported: () => true,
        storeFactory: MemoryDriveSyncStore.new,
        identityResolver: () async => identity,
        deviceId: 'device-ut',
      );
      await wiring.start();
      // No `changes` method and no versions → the substrate's full-listing
      // fallback profile (mvp), never `stub` (maxFileBytes > 0).
      expect(wiring.controller, isNotNull);
      expect(
        wiring.controller!.engine.provider.capabilities.maxFileBytes,
        greaterThan(0),
      );
      wiring.dispose();
    },
  );

  group('CRAP-gate coverage: static drivePathOf branches', () {
    Future<List<DrivePath?>> pumpAndMap(
      WidgetTester tester,
      DriveSyncWiring? wiring, {
      required List<String> envPaths,
    }) async {
      final captured = <DrivePath?>[];
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: DriveSyncScope(
            wiring: wiring,
            child: Builder(
              builder: (context) {
                for (final path in envPaths) {
                  captured.add(DriveSyncScope.drivePathOf(context, path));
                }
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );
      return captured;
    }

    testWidgets('whole-sandbox root (/) maps every env path onto /drive', (
      tester,
    ) async {
      final inner = MemoryExecutionEnv();
      final wrapped = DriveSyncWiring.wrapIfNeeded(
        _ainProduct(),
        inner,
        platformSupported: () => true,
      )!;
      final wiring = DriveSyncWiring(
        productConfig: _ainProduct(),
        innerEnv: inner,
        syncEnv: wrapped,
        driveBridge: _bridgeWithRegistration(),
        platformSupported: () => true,
        storeFactory: MemoryDriveSyncStore.new,
        identityResolver: () async => identity,
        deviceId: 'device-ut',
      );
      final mapped = await pumpAndMap(
        tester,
        wiring,
        envPaths: const [
          '/memory/x',
          'memory/x', // cwd-relative rides the sandbox root '/'
          '/',
        ],
      );
      expect(mapped[0]?.absolute, '/drive/memory/x');
      expect(mapped[1]?.absolute, '/drive/memory/x');
      expect(mapped[2]?.absolute, '/drive');
      wiring.dispose();
    });

    testWidgets('relative badge paths resolve through the live session cwd', (
      tester,
    ) async {
      final inner = MemoryExecutionEnv(cwd: '/chats/A');
      final wrapped = DriveSyncWiring.wrapIfNeeded(
        _ainProduct(),
        inner,
        platformSupported: () => true,
      )!;
      final wiring = DriveSyncWiring(
        productConfig: _ainProduct(),
        innerEnv: inner,
        syncEnv: wrapped,
        driveBridge: _bridgeWithRegistration(),
        platformSupported: () => true,
        storeFactory: MemoryDriveSyncStore.new,
        identityResolver: () async => identity,
        deviceId: 'device-ut',
      );
      final mapped = await pumpAndMap(
        tester,
        wiring,
        envPaths: const ['note.md', '/chats/A/legacy.md'],
      );
      expect(mapped[0]?.absolute, '/drive/chats/A/note.md');
      expect(
        mapped[1]?.absolute,
        '/drive/chats/A/legacy.md',
        reason: 'absolute legacy chat paths retain their namespace',
      );
      wiring.dispose();
    });

    testWidgets('a nested mount strips its root; outside and invalid paths '
        'stay null (sensitive names never get a badge)', (tester) async {
      final wiring = DriveSyncWiring(
        productConfig: _ainProduct(),
        innerEnv: MemoryExecutionEnv(),
        syncEnv: HydratingEnv(
          inner: MemoryExecutionEnv(),
          sandboxRoot: '/sessions',
        ),
        driveBridge: _bridgeWithRegistration(),
        platformSupported: () => true,
        storeFactory: MemoryDriveSyncStore.new,
        identityResolver: () async => identity,
        deviceId: 'device-ut',
      );
      final mapped = await pumpAndMap(
        tester,
        wiring,
        envPaths: const [
          '/sessions/x',
          '/sessions',
          '/other/x',
          '/sessions/x/..',
        ],
      );
      expect(mapped[0]?.absolute, '/drive/x');
      expect(mapped[1]?.absolute, '/drive');
      expect(mapped[2], isNull, reason: 'outside the mount');
      expect(mapped[3], isNull, reason: 'invalid drive segment');
      wiring.dispose();
    });

    testWidgets('no scope on the context maps nothing (stock Fa)', (
      tester,
    ) async {
      final captured = <DrivePath?>[];
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Builder(
            builder: (context) {
              captured.add(DriveSyncScope.drivePathOf(context, '/memory/x'));
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(captured.single, isNull);
    });
  });

  test('UT-WIRE-ID-COV: identity resolution covers the signed-out, '
      'unusable-jwt and cached-jwt arms', () async {
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _ainProduct(),
      inner,
      platformSupported: () => true,
    )!;
    DriveSyncWiring buildWiring({NetworkSessionManager? sessions}) =>
        DriveSyncWiring(
          productConfig: _ainProduct(),
          innerEnv: inner,
          syncEnv: wrapped,
          driveBridge: _bridgeWithRegistration(),
          platformSupported: () => true,
          storeFactory: MemoryDriveSyncStore.new,
          networkSessions: sessions,
          deviceId: 'device-ut',
        );

    // No session manager at all → signed out.
    final noSessions = buildWiring();
    expect(await noSessions.resolveIdentityForTest(), isNull);

    // A manager without an account, then with an empty jwt, then an
    // unusable (control-char-sub) jwt → all stay signed out.
    final manager = NetworkSessionManager(
      baseUrl: Uri.parse('https://ai-native.cloud'),
      wallet: await KeyWallet.load(MemoryWalletBackend()),
    );
    final wiring = buildWiring(sessions: manager);
    expect(await wiring.resolveIdentityForTest(), isNull);
    manager.jwt = '';
    expect(await wiring.resolveIdentityForTest(), isNull);
    manager.jwt = _jwtOf({'sub': 'bad\u0007sub'});
    expect(await wiring.resolveIdentityForTest(), isNull);

    // A usable sub claim signs the wiring in; the SAME jwt then resolves
    // to the cached identity without re-authenticating (no fence bump).
    manager.jwt = _jwtOf({'sub': 'user-123'});
    await wiring.start();
    expect(wiring.controller, isNotNull);
    final cached = await wiring.resolveIdentityForTest();
    expect(cached?.subject, 'user-123');
    expect(cached!.authGeneration, 1);
    noSessions.dispose();
    wiring.dispose();
  });

  test('UT-WIRE-ID-COV: awaitingIdentity tracks the signed-out wiring '
      '(gh-2657)', () async {
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _ainProduct(),
      inner,
      platformSupported: () => true,
    )!;
    DriveSyncWiring buildWiring({NetworkSessionManager? sessions}) =>
        DriveSyncWiring(
          productConfig: _ainProduct(),
          innerEnv: inner,
          syncEnv: wrapped,
          driveBridge: _bridgeWithRegistration(),
          platformSupported: () => true,
          storeFactory: MemoryDriveSyncStore.new,
          networkSessions: sessions,
          deviceId: 'device-ut',
        );

    // No session manager → driveSync is active but awaits an identity.
    final noSessions = buildWiring();
    await noSessions.start();
    expect(noSessions.awaitingIdentity, isTrue);

    // An account-less manager keeps the wiring awaiting.
    final manager = NetworkSessionManager(
      baseUrl: Uri.parse('https://ai-native.cloud'),
      wallet: await KeyWallet.load(MemoryWalletBackend()),
    );
    final wiring = buildWiring(sessions: manager);
    await wiring.start();
    expect(wiring.awaitingIdentity, isTrue);

    // A usable identity lands (the adoption/sign-in) → wired, no longer
    // awaiting.
    manager.jwt = _jwtOf({'sub': 'user-123'});
    await wiring.notifyIdentityChanged();
    expect(wiring.controller, isNotNull);
    expect(wiring.awaitingIdentity, isFalse);

    // Sign-out keeps the stack armed (queued writes) — the wiring is no
    // longer "awaiting": the drive panel's own unauthenticated banner is
    // the affordance for that state.
    manager.jwt = '';
    await wiring.notifyIdentityChanged();
    expect(wiring.awaitingIdentity, isFalse);
    // Let the controller's sign-out refresh settle before dispose.
    await Future<void>.delayed(Duration.zero);
    noSessions.dispose();
    wiring.dispose();
  });

  test('UT-WIRE-ID-COV: a driveSync-disabled product never awaits '
      '(gh-2657)', () async {
    final inner = MemoryExecutionEnv();
    final wiring = DriveSyncWiring(
      productConfig: _ainProduct(flag: false),
      innerEnv: inner,
      syncEnv: HydratingEnv(inner: inner, sandboxRoot: '/'),
      driveBridge: _bridgeWithRegistration(),
      platformSupported: () => true,
      storeFactory: MemoryDriveSyncStore.new,
      deviceId: 'device-ut',
    );
    await wiring.start();
    expect(wiring.awaitingIdentity, isFalse);
    wiring.dispose();
  });

  test('gh-2657 IT: after adopting the host session, the drive wiring '
      'resolves the JWT-sub identity', () async {
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _ainProduct(),
      inner,
      platformSupported: () => true,
    )!;
    final manager = NetworkSessionManager(
      baseUrl: Uri.parse('https://ai-native.cloud'),
      wallet: await KeyWallet.load(MemoryWalletBackend()),
    );
    final access = _jwtOf({
      'sub': 'host-subject-7',
      'email': 'user@example.com',
      'exp':
          DateTime.now()
              .toUtc()
              .add(const Duration(hours: 1))
              .millisecondsSinceEpoch ~/
          1000,
    });
    // Boot's adoption path: the host app's token pair becomes the wallet
    // account.
    final refresh = 'rt-adopted';
    await manager.adoptAccount(
      WalletAccount(
        provider: 'host',
        login: 'user@example.com',
        displayName: 'User',
        accessToken: access,
        refreshToken: refresh,
        accessExpiresAt: DateTime.utc(2099, 1, 1),
      ),
    );
    final seenTokens = <Object?>[];
    final wiring = DriveSyncWiring(
      productConfig: _ainProduct(),
      innerEnv: inner,
      syncEnv: wrapped,
      driveBridge: _bridgeWithRegistration(
        invoke: (method, args) async {
          if (method == 'quota') {
            seenTokens.add((args as Map)['sessionToken']);
            return {'used': 0, 'limit': 1024};
          }
          if (method == 'list') return {'items': [], 'hasMore': false};
          throw StateError('unexpected $method');
        },
      ),
      platformSupported: () => true,
      storeFactory: MemoryDriveSyncStore.new,
      networkSessions: manager,
      deviceId: 'device-ut',
    );
    await wiring.start();
    final identity = await wiring.resolveIdentityForTest();
    expect(identity, isNotNull);
    expect(identity!.subject, 'host-subject-7');
    expect(identity.tenantId, 'ai-native.cloud');
    expect(wiring.controller, isNotNull);
    expect(seenTokens, contains(access));
    await Future<void>.delayed(Duration.zero);
    wiring.dispose();
  });
}
