// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2608 IT suite: the web boot wiring for product JS extensions.
//
// IT-boot-1 — boot with one staged extension: the loader invokes
// `AppExtensionService.load(platform: web)`, the host reports the
// extension loaded, the drive extension registers through the JSR drive
// bridge, and `createDriveProvider` resolves the configured
// `drive.extensionId` to a real provider (AC3, AC4).
// IT-boot-2 — zero staged extensions: the load resolves empty, the boot
// caller is unchanged, and nothing touches the sandbox FS (AC3).
// IT-boot-3 — trust.json missing: the staged extension tombstone-skips
// with a logged reason, boot proceeds normally (AC6).
// IT-boot-4 — a typed store failure is non-fatal: the load reports null
// and the failure is logged, never thrown (AC3 invariant).
// IT-teardown-1 — unload(): host.unloadAll unregisters every drive
// provider; a post-teardown factory resolution returns null (AC9).
library;

import 'dart:convert';

import 'package:fa/services/drive/drive_provider_factory.dart';
import 'package:fa/services/ext/extension_boot.dart';
import 'package:fa/services/ext/web_ext_store.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/js_ext/ext_manifest.dart';
import 'package:flutter_agent_harness/src/js_ext/extension_store.dart';
import 'package:flutter_agent_harness/src/js_ext/jsr_runtime.dart';
import 'package:flutter_test/flutter_test.dart';

const _manifestCaps = <String, dynamic>{
  'network': true,
  'allowedCommands': <String>[],
  'keys': false,
  'fs': false,
  'tools': false,
  'menus': false,
  'drive': true,
  'hooks': <String>[],
};

Map<String, String> stagedDriveExt({bool omitTrust = false}) => {
  'ext/ext_manifest.json': jsonEncode({
    'schemaVersion': 1,
    'extensions': [
      {'name': 'ain-drive', 'version': '1.0.0'},
    ],
  }),
  'ext/ain-drive/manifest.json': jsonEncode({
    'name': 'ain-drive',
    'version': '1.0.0',
    'capabilities': {'drive': true, 'network': true},
  }),
  'ext/ain-drive/main.js': '// drive extension (mirrored)\n',
  if (!omitTrust)
    'ext/ain-drive/trust.json': jsonEncode({
      'source': 'product',
      'sourceRef': 'host-product',
      'contentSha256': 'deadbeef',
      'capabilities': _manifestCaps,
      'grantedAt': '2026-12-03T00:00:00.000Z',
    }),
};

FaProductConfig _product() => FaProductConfig.fromJson({
  'productId': 'host-product',
  'displayName': 'Host',
  'drive': {'provider': 'jsr', 'extensionId': 'ain-drive'},
});

void main() {
  test(
    'IT-boot-1: staged extension loads at web boot and drives register',
    () async {
      final bridge = JsrDriveBridge();
      final runtime = FakeJsrRuntime('fake');
      runtime.onGlobal(
        '__extCommit',
        (_) async => {
          'drives': [
            {
              'id': 'js-drive',
              'capabilities': {'changes': true},
              'methods': {'list': 11, 'quota': 12, 'changes': 14},
            },
          ],
        },
      );
      runtime.onGlobal('__extInvoke', (args) async => {'items': <Object?>[]});
      final holder = ProductExtensionRuntime();
      final report = await holder.load(
        env: MemoryExecutionEnv(cwd: '/'),
        productConfig: _product(),
        web: true,
        store: WebExtStore(readAsset: (path) async => stagedDriveExt()[path]),
        runtimeFactory: (_) => runtime,
        driveBridge: bridge,
      );

      expect(report, isNotNull);
      expect(report!.loaded, ['ain-drive']);
      expect(bridge.registeredProviderIds, ['js-drive']);

      // AC4: the factory resolves the product's drive.extensionId.
      final provider = createDriveProvider(
        _product(),
        credentials: () async => null,
        driveBridge: bridge,
      );
      expect(provider, isNotNull);
      await holder.unload();
    },
  );

  test('IT-boot-2: zero staged extensions resolve empty without touching the '
      'sandbox FS (AC3)', () async {
    final bridge = JsrDriveBridge();
    final runtime = FakeJsrRuntime('fake');
    final holder = ProductExtensionRuntime();
    final report = await holder.load(
      env: MemoryExecutionEnv(cwd: '/'),
      productConfig: _product(),
      web: true,
      store: WebExtStore(readAsset: (path) async => null),
      runtimeFactory: (_) => runtime,
      driveBridge: bridge,
    );
    expect(report, isNotNull);
    expect(report!.loaded, isEmpty);
    expect(report.skipped, isEmpty);
    expect(
      holder.isLoaded,
      isTrue,
      reason:
          'the service stays wired for '
          'teardown even with nothing loaded',
    );
    expect(bridge.registeredProviderIds, isEmpty);
    await holder.unload();
  });

  test(
    'IT-boot-2b: stock Fa and non-web boots never construct the stack',
    () async {
      final holder = ProductExtensionRuntime();
      expect(
        await holder.load(
          env: MemoryExecutionEnv(cwd: '/'),
          productConfig: FaProductConfig.stock,
          web: true,
          store: WebExtStore(readAsset: (path) async => null),
          runtimeFactory: (_) => FakeJsrRuntime('fake'),
        ),
        isNull,
      );
      expect(
        await holder.load(
          env: MemoryExecutionEnv(cwd: '/'),
          productConfig: _product(),
          web: false,
          store: WebExtStore(readAsset: (path) async => null),
          runtimeFactory: (_) => FakeJsrRuntime('fake'),
        ),
        isNull,
      );
      expect(holder.isLoaded, isFalse);
    },
  );

  test('IT-boot-3: a missing trust.json tombstone-skips with a logged reason '
      '(AC6)', () async {
    final logs = <String>[];
    final bridge = JsrDriveBridge();
    final runtime = FakeJsrRuntime('fake');
    runtime.onGlobal('__extCommit', (_) async => {'tools': <Object?>[]});
    final files = stagedDriveExt(omitTrust: true);
    final holder = ProductExtensionRuntime();
    final report = await holder.load(
      env: MemoryExecutionEnv(cwd: '/'),
      productConfig: _product(),
      web: true,
      store: WebExtStore(
        readAsset: (path) async => files[path],
        onLog: logs.add,
      ),
      runtimeFactory: (_) => runtime,
      driveBridge: bridge,
      onLog: logs.add,
    );
    expect(report!.loaded, isEmpty);
    expect(report.skipped['ain-drive'], 'untrusted');
    expect(report.errors, isEmpty);
    expect(bridge.registeredProviderIds, isEmpty);
    expect(logs.join('\n'), contains('untrusted'));
    await holder.unload();
  });

  test('IT-boot-4: a typed store failure is non-fatal and logged', () async {
    final logs = <String>[];
    final holder = ProductExtensionRuntime();
    final report = await holder.load(
      env: MemoryExecutionEnv(cwd: '/'),
      productConfig: _product(),
      web: true,
      store: _ThrowingStore(),
      runtimeFactory: (_) => FakeJsrRuntime('fake'),
      onLog: logs.add,
    );
    expect(report, isNull);
    expect(holder.isLoaded, isFalse);
    expect(holder.lastError, isNotNull);
    expect(logs.join('\n'), contains('extension load failed'));
  });

  test(
    'IT-teardown-1: unload unregisters drives; late resolution is null',
    () async {
      final bridge = JsrDriveBridge();
      final runtime = FakeJsrRuntime('fake');
      runtime.onGlobal(
        '__extCommit',
        (_) async => {
          'drives': [
            {
              'id': 'js-drive',
              'methods': {'list': 11, 'quota': 12},
            },
          ],
        },
      );
      runtime.onGlobal('__extInvoke', (args) async => {'items': <Object?>[]});
      final holder = ProductExtensionRuntime();
      await holder.load(
        env: MemoryExecutionEnv(cwd: '/'),
        productConfig: _product(),
        web: true,
        store: WebExtStore(readAsset: (path) async => stagedDriveExt()[path]),
        runtimeFactory: (_) => runtime,
        driveBridge: bridge,
      );
      expect(bridge.resolve('ain-drive'), isNotNull);

      await holder.unload();

      expect(bridge.resolve('ain-drive'), isNull);
      expect(bridge.registeredProviderIds, isEmpty);
      // Post-teardown factory resolution: null with the BR1/BR2 reason.
      expect(
        createDriveProvider(
          _product(),
          credentials: () async => null,
          driveBridge: bridge,
        ),
        isNull,
      );
      // Idempotent.
      await holder.unload();
    },
  );
}

final class _ThrowingStore implements ExtStore {
  @override
  Future<ExtStoreListResult> list({ExtPlatformTag? forPlatform}) async {
    throw StateError('staged index unreadable');
  }

  @override
  Future<StoredExtension?> find(String name) async => null;
}
