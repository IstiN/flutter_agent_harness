// Integration suite for the JS drive seam (gh-2589): a JS extension whose
// manifest declares `capabilities.drive` registers a provider through the
// bootstrap's `jsr.ext.drives.registerProvider` (mirrored on FakeJsrRuntime,
// exactly the parity_fake pattern) over the REAL JsExtensionHost + REAL
// JsrDriveBridge machinery. Covers AC1-AC8 and AC10 of the ticket.
library;

import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/js_ext/ext_bootstrap_js.dart';
import 'package:flutter_agent_harness/src/js_ext/ext_manifest.dart';
import 'package:flutter_agent_harness/src/js_ext/extension_host.dart';
import 'package:flutter_agent_harness/src/js_ext/extension_store.dart';
import 'package:flutter_agent_harness/src/js_ext/jsr_runtime.dart';
import 'package:flutter_agent_harness/src/js_ext/trust.dart';
import 'package:test/test.dart';

import 'helpers/scripted_env.dart';

/// The provider id the fixture extension registers.
const String kProviderId = 'ain-drive';

/// Handle table the mirrored bootstrap would have bound (same shape the
/// real `__extCommit()` emits: method names → handles).
const Map<String, int> kDriveHandles = {
  'list': 11,
  'quota': 12,
  'download': 13,
  'changes': 14,
};

/// Connection tokens used by the IT (never real credentials).
const String kTokenA = 'sess-token-AAA';
const String kTokenB = 'sess-token-BBB';

/// Dart mirror of a main.js that registers a drive provider (and, for the
/// handle-integrity test, a tool). `__extInvoke` dispatches on the handle
/// table exactly like the real `__extInvoke` global.
final class DriveExtMirror {
  bool registerDrive;
  bool registerTool;

  /// Raw (method, args) pairs every JS invoke received, in order.
  final List<(String, Object?)> calls = <(String, Object?)>[];

  /// Scripted per-method results; null → valid empty list.
  Object? Function(String method)? resultFor;

  /// Replaces the whole commit payload when set (hand-forged descriptors).
  Map<String, dynamic>? commitOverride;

  /// The commit payload the last `__extCommit()` returned.
  Map<String, dynamic>? lastCommit;

  DriveExtMirror({this.registerDrive = true, this.registerTool = false});

  Map<String, dynamic> commitPayload() =>
      commitOverride ??
      {
        if (registerTool)
          'tools': [
            {
              'name': 'drive_probe_tool',
              'description': 'probe',
              'parameters': {'type': 'object', 'properties': {}},
              'tier': 'read',
              'handle': 5,
            },
          ],
        if (registerDrive)
          'drives': [
            {
              'id': kProviderId,
              'capabilities': {'changes': true},
              'methods': kDriveHandles,
            },
          ],
      };

  void install(FakeJsrRuntime runtime) {
    runtime.onGlobal('__extCommit', (_) async {
      lastCommit = commitPayload();
      return lastCommit;
    });
    runtime.onGlobal('__extInvoke', (args) async {
      final handle = args[0]! as int;
      final payload = args.length > 1 ? args[1] : null;
      final method = kDriveHandles.entries
          .where((entry) => entry.value == handle)
          .map((entry) => entry.key)
          .firstOrNull;
      calls.add((method ?? 'tool', payload));
      if (method == null) return 'tool-ok';
      final scripted = resultFor?.call(method);
      if (scripted != null) return scripted;
      if (method == 'quota') return {'used': 1, 'limit': 10};
      return {'items': [], 'hasMore': false};
    });
  }
}

/// Installs one extension named [name] with the given drive capability and
/// loads it through a real [JsExtensionHost] over [mirror]'s FakeJsrRuntime.
/// Returns the host and the runtime; [logs] receives the host log.
Future<(JsExtensionHost, FakeJsrRuntime)> installDriveExt(
  DriveExtMirror mirror, {
  required String name,
  required bool driveCapability,
  required List<String> logs,
  JsrDriveBridge? driveBridge,
  String dir = '/proj',
  bool toolsCapability = false,
}) async {
  _mirrors[name] = mirror;
  final env = ScriptedShellEnv(cwd: dir);
  final store = ExtensionStore(env: env, projectDir: dir, userDir: '/home');
  final caps = <String, Object?>{
    'drive': driveCapability,
    if (toolsCapability) 'tools': true,
  };
  final files = <String, String>{
    'manifest.json': jsonEncode({
      'name': name,
      'kind': 'cli-extension',
      'version': '1.0.0',
      'capabilities': caps,
    }),
    'main.js': '// drive extension (mirrored by the fake runtime)',
  };
  await store.write(
    name,
    files: files,
    trust: TrustRecord(
      source: ExtTrustSource.local,
      sourceRef: '$dir/.fah/js-ext/$name',
      contentSha256: extContentHash(files),
      capabilities: caps,
      grantedAt: DateTime.utc(2026),
    ),
  );
  FakeJsrRuntime? runtime;
  final host = JsExtensionHost(
    env: env,
    store: store,
    runtimeFactory: (_) {
      runtime = FakeJsrRuntime('fake');
      mirror.install(runtime!);
      return runtime!;
    },
    bootstrapJs: '$kExtTransportStdioJs\n;\n$kExtBootstrapCoreJs',
    driveBridge: driveBridge,
  )..onLog = logs.add;
  final report = await host.loadAll(platform: ExtPlatformTag.cli);
  expect(
    report,
    isA<ExtLoadReport>()
        .having((r) => r.errors, 'errors', isEmpty)
        .having((r) => r.skipped, 'skipped', isEmpty)
        .having((r) => r.loaded, 'loaded', [name]),
    reason: 'extension must load cleanly',
  );
  expect(
    report.errors,
    isEmpty,
    reason: 'no load errors expected: ${report.errors}',
  );
  expect(report.skipped, isEmpty, reason: 'no skips expected');
  return (host, runtime!);
}

/// The provider resolved for [extensionId], adapted with [credentials]
/// (default: no credentials → null session token).
JsrBridgeRemoteDriveProvider providerFor(
  JsrDriveBridge bridge,
  String extensionId, {
  ConnectionCredentials? credentials,
}) {
  final registration = bridge.resolve(extensionId);
  expect(registration, isNotNull, reason: 'provider must be registered');
  return JsrBridgeRemoteDriveProvider(
    registration: registration!,
    credentials: credentials ?? (() async => null) as ConnectionCredentials,
  );
}

void main() {
  final logs = <String>[];
  tearDown(logs.clear);

  group('AC1/AC2 — registration capability gate', () {
    test('granted extension registers; id visible (AC1)', () async {
      final bridge = JsrDriveBridge();
      final (host, _) = await installDriveExt(
        DriveExtMirror(),
        name: 'drive-ok',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      expect(bridge.registeredProviderIds, [kProviderId]);
      final registration = bridge.resolve('drive-ok');
      expect(registration!.providerId, kProviderId);
      expect(registration.methods, {'list', 'quota', 'download', 'changes'});
      expect(registration.capabilities.supportsChanges, isTrue);
      await host.dispose();
      // dispose unregisters everything.
      expect(bridge.registeredProviderIds, isEmpty);
    });

    test('ungranted extension rejected + logged, stays loaded (AC2)', () async {
      final bridge = JsrDriveBridge();
      final (host, _) = await installDriveExt(
        DriveExtMirror(),
        name: 'drive-no-grant',
        driveCapability: false,
        logs: logs,
        driveBridge: bridge,
      );
      expect(bridge.registeredProviderIds, isEmpty);
      expect(
        logs.join('\n'),
        contains('drive-no-grant'),
        reason: 'rejection names the extension id',
      );
      expect(logs.join('\n').toLowerCase(), contains('drive capability'));
      await host.dispose();
    });

    test(
      'declared drive without a bridge is logged, not fatal (AC2)',
      () async {
        final (host, _) = await installDriveExt(
          DriveExtMirror(),
          name: 'drive-no-bridge',
          driveCapability: true,
          logs: logs,
          driveBridge: null,
        );
        expect(logs.join('\n'), contains('drive-no-bridge'));
        await host.dispose();
      },
    );
  });

  group('AC3/AC4 — per-call session token', () {
    test('every invoke carries the owning connection token (AC3)', () async {
      final bridge = JsrDriveBridge();
      final (host, _) = await installDriveExt(
        DriveExtMirror(),
        name: 'conn-x',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      final provider = providerFor(
        bridge,
        'conn-x',
        credentials: () async => kTokenA,
      );
      final result = await provider.list('/Docs');
      expect(result.items, isEmpty);
      expect(await provider.connectionToken(), kTokenA);
      final listCall = mirrorCall('conn-x', 'list');
      final args = listCall.$2! as Map;
      expect(args['path'], '/Docs');
      expect(args['sessionToken'], kTokenA);
      await host.dispose();
    });

    test('two interleaved connections never cross tokens (AC3)', () async {
      final bridge = JsrDriveBridge();
      // One extension serves both connections; each adapter resolves its
      // own connection's credentials.
      final (host, _) = await installDriveExt(
        DriveExtMirror(),
        name: 'shared-ext',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      final registration = bridge.resolve('shared-ext')!;
      final providerA = JsrBridgeRemoteDriveProvider(
        registration: registration,
        credentials: () async => kTokenA,
      );
      final providerB = JsrBridgeRemoteDriveProvider(
        registration: registration,
        credentials: () async => kTokenB,
      );
      final results = await Future.wait([
        providerA.list('/a'),
        providerB.list('/b'),
      ]);
      expect(results, hasLength(2));
      // Exactly two JS invokes happened, each with its own token.
      expect(callsOf('shared-ext'), hasLength(2));
      final tokens = callsOf(
        'shared-ext',
      ).map((call) => (call.$2! as Map)['sessionToken']).toList();
      expect(tokens, unorderedEquals([kTokenA, kTokenB]));
      // The adapter identity is the token's source: first call = A's.
      expect((callsOf('shared-ext').first.$2! as Map)['sessionToken'], kTokenA);
      await host.dispose();
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('null credentials → null sessionToken, call proceeds (AC4)', () async {
      final bridge = JsrDriveBridge();
      final (host, _) = await installDriveExt(
        DriveExtMirror(),
        name: 'no-creds',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      final provider = providerFor(bridge, 'no-creds');
      final result = await provider.list('/x');
      expect(result.items, isEmpty);
      final args = mirrorCall('no-creds', 'list').$2! as Map;
      expect(args.containsKey('sessionToken'), isTrue);
      expect(args['sessionToken'], isNull);
      await host.dispose();
    });

    test('token rotation between calls propagates immediately', () async {
      final bridge = JsrDriveBridge();
      final (host, _) = await installDriveExt(
        DriveExtMirror(),
        name: 'rotating',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      var token = kTokenA;
      final provider = providerFor(
        bridge,
        'rotating',
        credentials: () async => token,
      );
      await provider.list('/1');
      token = kTokenB; // rotate host-side between calls
      await provider.list('/2');
      final calls = callsOf('rotating');
      expect((calls[0].$2! as Map)['sessionToken'], kTokenA);
      expect((calls[1].$2! as Map)['sessionToken'], kTokenB);
      await host.dispose();
    });
  });

  group('AC5 — token never leaks into registration surfaces', () {
    test('commit payload, handle table and logs are token-free', () async {
      final bridge = JsrDriveBridge(onLog: logs.add);
      final mirror = DriveExtMirror();
      final (host, _) = await installDriveExt(
        mirror,
        name: 'scan-me',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      final provider = providerFor(
        bridge,
        'scan-me',
        credentials: () async => kTokenA,
      );
      await provider.list('/scan');
      // The registration message (commit payload descriptor).
      final registrationJson = jsonEncode(mirror.lastCommit);
      // The invoke-visible handle table (method names → integer handles).
      final handlesJson = jsonEncode(kDriveHandles);
      // Host + bridge logs.
      final logText = logs.join('\n');
      expect(
        registrationJson.contains(kTokenA),
        isFalse,
        reason: 'registration message must not carry the token',
      );
      expect(
        handlesJson.contains(kTokenA),
        isFalse,
        reason: 'handle table must not carry the token',
      );
      expect(
        logText.contains(kTokenA),
        isFalse,
        reason: 'host/bridge logs must not carry the token',
      );
      // The ONLY place the token ever appeared is the invoke args
      // (args.sessionToken) — asserted in AC3's tests.
      await host.dispose();
    });
  });

  group('AC6 — unload unregisters', () {
    test(
      'disable unregisters; late invoke fails typed; no invoke attempted',
      () async {
        final bridge = JsrDriveBridge();
        final (host, _) = await installDriveExt(
          DriveExtMirror(),
          name: 'unload-me',
          driveCapability: true,
          logs: logs,
          driveBridge: bridge,
        );
        final stale = providerFor(
          bridge,
          'unload-me',
          credentials: () async => kTokenA,
        );
        await host.disable('unload-me');
        // Factory resolution is dead (BR1/BR2: disabled with reason = null).
        expect(bridge.resolve('unload-me'), isNull);
        expect(bridge.registeredProviderIds, isEmpty);
        // A provider built before the unload fails typed; the JS side is
        // never invoked again.
        final callsBefore = callsOf('unload-me').length;
        await expectLater(
          stale.list('/late'),
          throwsA(isA<DriveInvalidResponseError>()),
        );
        expect(callsOf('unload-me'), hasLength(callsBefore));
        // Re-enable replays the registration (E9).
        await host.enable('unload-me');
        expect(bridge.resolve('unload-me'), isNotNull);
        final revived = providerFor(bridge, 'unload-me');
        await revived.list('/again');
        expect(callsOf('unload-me'), hasLength(callsBefore + 1));
        await host.dispose();
      },
    );
  });

  group('AC7 — malformed descriptors via the JS path', () {
    for (final (name, descriptor) in [
      (
        'empty id',
        {
          'id': '',
          'methods': {'list': 1, 'quota': 2},
        },
      ),
      (
        'missing list',
        {
          'id': 'p',
          'methods': {'quota': 2},
        },
      ),
      (
        'unknown method name',
        {
          'id': 'p',
          'methods': {'list': 1, 'quota': 2, 'reboot': 3},
        },
      ),
      (
        'changes without the changes method',
        {
          'id': 'p',
          'capabilities': {'changes': true},
          'methods': {'list': 1, 'quota': 2},
        },
      ),
    ]) {
      test('rejected + extension keeps running: $name', () async {
        final bridge = JsrDriveBridge(onLog: logs.add);
        final mirror = DriveExtMirror()
          ..registerDrive = false
          ..registerTool = true;
        final env = ScriptedShellEnv(cwd: '/proj');
        final store = ExtensionStore(
          env: env,
          projectDir: '/proj',
          userDir: '/home',
        );
        final files = <String, String>{
          'manifest.json': jsonEncode({
            'name': 'broken-drive',
            'kind': 'cli-extension',
            'version': '1.0.0',
            'capabilities': {'drive': true, 'tools': true},
          }),
          'main.js': '// broken descriptor fixture',
        };
        await store.write(
          'broken-drive',
          files: files,
          trust: TrustRecord(
            source: ExtTrustSource.local,
            sourceRef: '/proj/.fah/js-ext/broken-drive',
            contentSha256: extContentHash(files),
            capabilities: const {'drive': true, 'tools': true},
            grantedAt: DateTime.utc(2026),
          ),
        );
        final runtime = FakeJsrRuntime('fake');
        mirror.install(runtime);
        runtime.onGlobal(
          '__extCommit',
          (_) async => {
            'tools': mirror.commitPayload()['tools'],
            'drives': [descriptor],
          },
        );
        final host = JsExtensionHost(
          env: env,
          store: store,
          runtimeFactory: (_) => runtime,
          bootstrapJs: '$kExtTransportStdioJs\n;\n$kExtBootstrapCoreJs',
          driveBridge: bridge,
        )..onLog = logs.add;
        final report = await host.loadAll(platform: ExtPlatformTag.cli);
        // The extension keeps running (loaded, tool registered).
        expect(report.loaded, ['broken-drive']);
        expect(report.errors, isEmpty);
        expect(host.tools.map((tool) => tool.name), ['drive_probe_tool']);
        expect(bridge.registeredProviderIds, isEmpty);
        // Rejection logged naming the extension.
        expect(logs.join('\n'), contains('broken-drive'));
        await host.dispose();
      });
    }

    test('methods list (no handles) is rejected before the bridge', () async {
      final bridge = JsrDriveBridge(onLog: logs.add);
      final mirror = DriveExtMirror()
        ..commitOverride = {
          'drives': [
            {
              'id': 'handleless-drive',
              'methods': ['list', 'quota'],
            },
          ],
        };
      final (host, _) = await installDriveExt(
        mirror,
        name: 'handleless',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      // Hand-forged commit: bridge-valid names but no handle mapping — the
      // host could never invoke them.
      expect(bridge.registeredProviderIds, isEmpty);
      expect(logs.join('\n'), contains('handleless'));
      await host.dispose();
    });
  });

  group('gh-2589 rework — upload-flow method without a bound handle', () {
    test('fails typed host-side naming the method; JS is never handed a null '
        'handle', () async {
      final bridge = JsrDriveBridge(onLog: logs.add);
      final mirror = DriveExtMirror()
        ..commitOverride = {
          'drives': [
            {
              'id': 'partial-upload',
              'capabilities': {'openUpload': true},
              // list + quota satisfy the required-method gate; openUpload
              // alone unlocks the adapter's upload flow, but uploadChunk /
              // commitUpload / abortUpload are NOT bound.
              'methods': {'list': 1, 'quota': 2, 'openUpload': 3},
            },
          ],
        };
      final (host, runtime) = await installDriveExt(
        mirror,
        name: 'partial-upload-ext',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      // Track EVERY handle the host closure forwards into JS, nulls
      // included (the default mirror would crash casting a null handle).
      final jsHandles = <Object?>[];
      runtime.onGlobal('__extInvoke', (args) async {
        jsHandles.add(args.isEmpty ? '<no args>' : args[0]);
        return args.isNotEmpty && args[0] == 3
            ? {'uploadId': 'up1'}
            : {'items': [], 'hasMore': false};
      });
      final provider = providerFor(
        bridge,
        'partial-upload-ext',
        credentials: () async => kTokenA,
      );
      final handle = await provider.openUpload(
        DriveUploadIntent(
          path: '/f1',
          size: 5,
          sha256:
              'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          operationId: 'op-12345678',
        ),
      );
      expect(jsHandles, [3], reason: 'openUpload reached JS through handle 3');
      await expectLater(
        handle.upload(Stream.value(utf8.encode('hello'))),
        throwsA(
          isA<DriveInvalidResponseError>().having(
            (error) => error.message,
            'message',
            'provider "partial-upload" does not implement "uploadChunk"',
          ),
        ),
      );
      // The missing-handle call failed HOST-side: no JS invoke with a null
      // handle, no retryable-looking transient from the JS crash path.
      expect(jsHandles, [3]);
      await host.dispose();
    });
  });

  group('AC8 — in-band envelopes map to typed errors via the JS path', () {
    test('each known code maps exactly as the Dart path does', () async {
      final bridge = JsrDriveBridge();
      final mirror = DriveExtMirror();
      final (host, _) = await installDriveExt(
        mirror,
        name: 'envelopes',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      final provider = providerFor(
        bridge,
        'envelopes',
        credentials: () async => kTokenA,
      );
      Object? envelope(String code, [Map<String, Object?> extra = const {}]) =>
          {
            'error': {'code': code, ...extra},
          };
      final cases = <(String, Object?, Type, dynamic)>[
        (
          'conflict',
          envelope('conflict', {'currentRevision': 'rev-7'}),
          DriveConflictError,
          'rev-7',
        ),
        (
          'graceReadonly',
          envelope('graceReadonly'),
          DriveGraceReadonlyError,
          null,
        ),
        (
          'notFound',
          envelope('notFound', {'id': 'f-1'}),
          DriveNotFoundError,
          'f-1',
        ),
        (
          'unauthenticated',
          envelope('unauthenticated'),
          DriveUnauthenticatedError,
          null,
        ),
        (
          'fileTooLarge',
          envelope('fileTooLarge', {'maxBytes': 99}),
          DriveTooLargeError,
          99,
        ),
        ('staleCursor', envelope('staleCursor'), DriveStaleCursorError, null),
        (
          'retryable',
          envelope('retryable', {'status': 503}),
          DriveTransientError,
          503,
        ),
        (
          'mysteryCode',
          envelope('mysteryCode'),
          DriveInvalidResponseError,
          null,
        ),
      ];
      for (final (code, payload, type, field) in cases) {
        mirror.resultFor = (_) => payload;
        if (type == DriveQuotaExceededError) continue;
        try {
          await provider.list('/x');
          fail('expected typed error for $code');
        } on DriveProviderError catch (error) {
          expect(error.runtimeType, type, reason: 'code $code → $type');
          if (field != null) {
            expect(
              switch (error) {
                DriveConflictError e => e.currentRevision,
                DriveNotFoundError e => e.id,
                DriveTooLargeError e => e.maxBytes,
                DriveTransientError e => e.statusCode,
                _ => null,
              },
              field,
              reason: 'code $code carries its field',
            );
          }
        }
      }
      // quotaExceeded flows through quota().
      mirror.resultFor = (method) => method == 'quota'
          ? {
              'error': {'code': 'quotaExceeded', 'used': 90, 'limit': 100},
            }
          : null;
      await expectLater(
        provider.quota(),
        throwsA(
          isA<DriveQuotaExceededError>()
              .having((e) => e.used, 'used', 90)
              .having((e) => e.limit, 'limit', 100),
        ),
      );
      await host.dispose();
    });
  });

  group('AC10 — handle-table integrity (REG-tools-1)', () {
    test('tools/slash flows unaffected by drive register/unregister', () async {
      final bridge = JsrDriveBridge();
      final mirror = DriveExtMirror()..registerTool = true;
      final (host, runtime) = await installDriveExt(
        mirror,
        name: 'mixed-ext',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
        toolsCapability: true,
      );
      final payload = mirror.lastCommit!;
      expect(payload['tools'], hasLength(1));
      expect(payload['drives'], hasLength(1));
      // Tool works.
      final tool = host.tools.single;
      final result = await tool.execute({'x': 1}, null, null);
      expect(resultText(result), 'tool-ok');
      expect(mirror.calls.last.$1, 'tool');
      expect(mirror.calls.last.$2, {'x': 1});
      // Drive call works.
      final provider = providerFor(bridge, 'mixed-ext');
      await provider.list('/');
      // Drive unregistration leaves the tool intact.
      await host.disable('mixed-ext');
      expect(bridge.registeredProviderIds, isEmpty);
      await host.enable('mixed-ext');
      final toolAfter = host.tools.single;
      final resultAfter = await toolAfter.execute({'y': 2}, null, null);
      expect(resultText(resultAfter), 'tool-ok');
      // The handle table the host drives is unchanged (same payload).
      expect(mirror.lastCommit, payload);
      await host.dispose();
    });
  });

  group('E10 — a result key named sessionToken is data, never credentials', () {
    test('list result carrying sessionToken parses as data', () async {
      final bridge = JsrDriveBridge();
      final mirror = DriveExtMirror()
        ..resultFor = (_) => {
          'items': [
            {
              'id': 'f-1',
              'path': '/f-1',
              'revision': 'r-1',
              'sessionToken': 'echo-attempt',
            },
          ],
          'hasMore': false,
          'sessionToken': 'echo-attempt',
        };
      final (host, _) = await installDriveExt(
        mirror,
        name: 'echo-ext',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      final provider = providerFor(
        bridge,
        'echo-ext',
        credentials: () async => kTokenA,
      );
      final result = await provider.list('/x');
      // Validated shape: the extra key is dropped as data; the echoed
      // token is never fed back into credentials.
      expect(result.items.single.id, 'f-1');
      // The next call still resolves the REAL connection token.
      await provider.list('/y');
      expect((callsOf('echo-ext').last.$2! as Map)['sessionToken'], kTokenA);
      await host.dispose();
    });
  });

  group('E2 — duplicate id across extensions (IT-dup-1)', () {
    test('last wins + warning; token goes to the new owner only', () async {
      final bridge = JsrDriveBridge(onLog: logs.add);
      final (hostA, _) = await installDriveExt(
        DriveExtMirror(),
        name: 'owner-a',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      final staleProvider = providerFor(
        bridge,
        'owner-a',
        credentials: () async => kTokenA,
      );
      final (hostB, _) = await installDriveExt(
        DriveExtMirror(),
        name: 'owner-b',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
        dir: '/proj2',
      );
      // Same provider id, different extension: last wins, warned.
      expect(bridge.registeredProviderIds, [kProviderId]);
      expect(logs.join('\n'), contains('last wins'));
      // The old owner's delivery stops immediately (typed, no JS invoke).
      final callsA = callsOf('owner-a').length;
      await expectLater(
        staleProvider.list('/stale'),
        throwsA(isA<DriveInvalidResponseError>()),
      );
      expect(callsOf('owner-a'), hasLength(callsA));
      // The new owner receives ITS connection's token.
      final fresh = providerFor(
        bridge,
        'owner-b',
        credentials: () async => kTokenB,
      );
      await fresh.list('/fresh');
      expect((callsOf('owner-b').last.$2! as Map)['sessionToken'], kTokenB);
      await hostA.dispose();
      await hostB.dispose();
    });
  });

  group('teardown — unloadAll (gh-2608 AC9)', () {
    test(
      'unregisters every drive provider; post-teardown resolve is null',
      () async {
        final bridge = JsrDriveBridge();
        final logs = <String>[];
        final (host, _) = await installDriveExt(
          DriveExtMirror(),
          name: 'teardown-ext',
          driveCapability: true,
          logs: logs,
          driveBridge: bridge,
        );
        expect(bridge.resolve('teardown-ext'), isNotNull);

        await host.unloadAll();

        // Post-teardown factory resolution: null → the drive slot hides with
        // a reason (BR1/BR2); the adapter of a stale registration fails typed.
        expect(bridge.resolve('teardown-ext'), isNull);
        expect(bridge.registeredProviderIds, isEmpty);
      },
    );

    test('is idempotent and safe on an idle host', () async {
      final bridge = JsrDriveBridge();
      final logs = <String>[];
      final (host, _) = await installDriveExt(
        DriveExtMirror(),
        name: 'teardown-idle',
        driveCapability: true,
        logs: logs,
        driveBridge: bridge,
      );
      await host.unloadAll();
      await host.unloadAll();
      expect(bridge.resolve('teardown-idle'), isNull);
    });
  });
}

// --- per-extension call capture ---------------------------------------------

final Map<String, DriveExtMirror> _mirrors = {};

DriveExtMirror mirrorFor(String name) => _mirrors.putIfAbsent(name, () {
  throw StateError('no mirror installed for $name');
});

List<(String, Object?)> callsOf(String name) => mirrorFor(name).calls;

(String, Object?) mirrorCall(String name, String method) =>
    callsOf(name).firstWhere((call) => call.$1 == method);

String resultText(ToolExecutionResult result) =>
    result.content.whereType<TextContent>().map((block) => block.text).join();
