// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:fa/services/cloud/drive_sync_wiring.dart';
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
      'sub (or opaque token) keeps the drive signed out', () {
    final good = DriveSyncWiring.resolveDriveIdentity(
      jwt: _jwtOf({'sub': 'user-123', 'email': 'x@y.z'}),
      tenantId: 'ai-native.cloud',
      deviceId: 'd1',
      nextGeneration: () => 1,
    );
    expect(good?.subject, 'user-123');
    expect(good?.tenantId, 'ai-native.cloud');
    expect(good?.deviceId, 'd1');

    expect(
      DriveSyncWiring.resolveDriveIdentity(
        jwt: _jwtOf({'sub': 'x@y.z'}),
        tenantId: 't',
        deviceId: 'd1',
        nextGeneration: () => 1,
      ),
      isNull,
      reason: 'the subject is never an email',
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

  test('UT-WIRE-LIFE-1: sign-out detaches the fence (no capture); '
      'sign-in re-fences and flushes the queued write', () async {
    final inner = MemoryExecutionEnv();
    final wrapped = DriveSyncWiring.wrapIfNeeded(
      _ainProduct(),
      inner,
      platformSupported: () => true,
    )!;
    CloudIdentity? current = identity;
    final wiring = DriveSyncWiring(
      productConfig: _ainProduct(),
      innerEnv: inner,
      syncEnv: wrapped,
      driveBridge: _bridgeWithRegistration(),
      platformSupported: () => true,
      storeFactory: MemoryDriveSyncStore.new,
      identityResolver: () async => current,
      deviceId: 'device-ut',
    );
    await wiring.start();
    final controller = wiring.controller!;
    expect(controller.signedOut, isFalse);

    // Signed out through the REAL flow (the wiring re-evaluates the
    // identity fence): the decorator stops capturing (pure passthrough)
    // and the controller enters the zero-network state.
    current = null;
    await wiring.notifyIdentityChanged();
    expect(controller.signedOut, isTrue);
    expect(
      wiring.controller,
      isNotNull,
      reason:
          'the controller survives '
          'sign-out so queued writes can flush on sign-in',
    );
    await wrapped.writeFile('/memory/after-signout.md', 'queued');
    expect(
      (await inner.exists('/drive/memory/after-signout.md')).getOrThrow(),
      isFalse,
      reason: 'an unwired decorator must not map or capture',
    );
    // The local write still happened (queue-then-flush contract).
    expect(
      (await inner.exists('/memory/after-signout.md')).getOrThrow(),
      isTrue,
    );

    // Sign back in: the wiring re-scopes (the sign-in fence equals the
    // sign-out one — same account), the QUEUED write flushes (AC4), and
    // captures work again through the re-fetched controller.
    current = identity;
    await wiring.notifyIdentityChanged();
    final rewired = wiring.controller!;
    expect(rewired.signedOut, isFalse);
    // Give the scheduled queued-write flush a beat.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final flushed = await rewired.engine.store.load(rewired.scope.mountKey);
    expect(
      flushed.pending.any(
        (op) => op.path.absolute == '/drive/memory/after-signout.md',
      ),
      isFalse,
      reason: 'AC4: queued writes flush after sign-in',
    );
    await wrapped.writeFile('/memory/after-signin.md', 'captured again');
    final recheck = await rewired.engine.store.load(rewired.scope.mountKey);
    expect(
      recheck.pending.any(
        (op) => op.path.absolute == '/drive/memory/after-signin.md',
      ),
      isTrue,
    );
    wiring.dispose();
  });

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
}
