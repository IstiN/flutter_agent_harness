// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/cloud/drive_sync_controller.dart';
import 'package:fa/services/cloud/drive_sync_wiring.dart';
import 'package:fa/ui/widgets/file_browser.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import '../drive_sync_test_helper.dart'
    show NoopDriveProvider, testDriveIdentity, testDriveScope;

/// gh-2631 T6/R3 — per-file sync badges (R3): rows keyed off
/// `controller.stateFor(path)` render status glyphs + tooltips; the quota
/// band names the provider limit; stock (no controller) renders nothing.
void main() {
  Future<DriveSyncController> seedController({
    required ExecutionEnv env,
    required DrivePath drivePath,
    required DriveSyncStatus status,
    String? details,
    bool dirty = false,
  }) async {
    final store = MemoryDriveSyncStore();
    await store.save(
      DriveWorkspaceSnapshot.empty(testDriveScope.mountKey).copyWith(
        files: {
          drivePath.absolute: DriveFileState(
            collisionKey: drivePath.collisionKey,
            localRevision: 1,
            remoteRevision: status == DriveSyncStatus.cloudOnly ? 'r1' : null,
            status: status,
            dirty: dirty,
            contentLocal:
                status != DriveSyncStatus.cloudOnly &&
                status != DriveSyncStatus.conflict,
            providerDetails: details,
            size: 3,
          ),
        },
      ),
      expectedStorageRevision: 0,
    );
    final controller = DriveSyncController(
      engine: DriveSyncEngine(
        provider: NoopDriveProvider(),
        store: store,
        env: env,
      ),
      scope: testDriveScope,
      initialIdentity: testDriveIdentity,
      autoLoad: false,
    );
    await controller.refresh();
    return controller;
  }

  Future<void> pumpBrowser(
    WidgetTester tester, {
    required ExecutionEnv env,
    DriveSyncController? controller,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildFaTheme(
          direction: FaVisualDirection.glass,
          brightness: Brightness.dark,
        ),
        home: DriveSyncScope(
          controller: controller,
          child: Scaffold(
            body: FileBrowser(
              env: env,
              initialPath: '/memory',
              driveSyncController: controller,
              drivePathMapper: (envPath) => _mapEnvPath(envPath),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('stock Files renders no per-file badge', (tester) async {
    final env = MemoryExecutionEnv();
    await env.writeFile('/memory/plain.md', 'abc');
    await pumpBrowser(tester, env: env);
    expect(find.byKey(const ValueKey('driveBadge-plain.md')), findsNothing);
  });

  testWidgets('a cloud-only row shows the cloud-only badge with tooltip', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    await env.writeFile('/memory/remote.md', 'abc');
    final controller = await seedController(
      env: env,
      drivePath: DrivePath.parse('/drive/memory/remote.md'),
      status: DriveSyncStatus.cloudOnly,
    );
    await pumpBrowser(tester, env: env, controller: controller);
    final badge = find.byKey(const ValueKey('driveBadge-remote.md'));
    expect(badge, findsOneWidget);
    expect(
      find.descendant(of: badge, matching: find.byType(Tooltip)),
      findsOneWidget,
    );
  });

  testWidgets('a synced row shows the synced badge and a local-only row '
      'shows the explicit cloud_off badge (PRRT_…D29J)', (tester) async {
    final env = MemoryExecutionEnv();
    await env.writeFile('/memory/local.md', 'abc');
    await env.writeFile('/memory/synced.md', 'abc');
    final store = MemoryDriveSyncStore();
    await store.save(
      DriveWorkspaceSnapshot.empty(testDriveScope.mountKey).copyWith(
        files: {
          '/drive/memory/synced.md': DriveFileState(
            collisionKey: DrivePath.parse(
              '/drive/memory/synced.md',
            ).collisionKey,
            localRevision: 1,
            remoteRevision: 'r1',
            status: DriveSyncStatus.synced,
            contentLocal: true,
          ),
        },
      ),
      expectedStorageRevision: 0,
    );
    final controller = DriveSyncController(
      engine: DriveSyncEngine(
        provider: NoopDriveProvider(),
        store: store,
        env: env,
      ),
      scope: testDriveScope,
      initialIdentity: testDriveIdentity,
      autoLoad: false,
    );
    await controller.refresh();
    await pumpBrowser(tester, env: env, controller: controller);
    expect(find.byKey(const ValueKey('driveBadge-synced.md')), findsOneWidget);
    // AC4/R3: local-only is VISIBLE (cloud_off + tooltip) — badge absence
    // would leave "never synced" indistinguishable from "synced".
    final localBadge = find.byKey(const ValueKey('driveBadge-local.md'));
    expect(localBadge, findsOneWidget);
    expect(
      find.descendant(of: localBadge, matching: find.byType(Tooltip)),
      findsOneWidget,
    );
  });

  testWidgets('a quotaExceeded overall state names the limit in the band', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    await env.writeFile('/memory/big.md', 'abc');
    final controller = await seedController(
      env: env,
      drivePath: DrivePath.parse('/drive/memory/big.md'),
      status: DriveSyncStatus.quotaExceeded,
      details: 'file exceeds provider limit (104857600 > 52428800)',
      dirty: true,
    );
    await pumpBrowser(tester, env: env, controller: controller);
    expect(
      find.byKey(const ValueKey('fileBrowserDriveSyncDetail')),
      findsOneWidget,
    );
    expect(
      find.textContaining('52428800'),
      findsOneWidget,
      reason: 'AC6: the banner names the limit',
    );
  });
}

/// The env→drive mapping the Files surfaces get from the scope: the
/// whole-sandbox `/` mount (gh-2631 R2).
DrivePath? _mapEnvPath(String envPath) {
  final normalized = envPath.startsWith('/') ? envPath : '/$envPath';
  try {
    return DrivePath.parse('/drive$normalized');
  } on FormatException {
    return null;
  }
}
