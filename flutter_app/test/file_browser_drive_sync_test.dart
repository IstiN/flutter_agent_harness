import 'package:fa/services/cloud/drive_sync_controller.dart';
import 'package:fa/ui/widgets/file_browser.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import 'drive_sync_test_helper.dart';

void main() {
  Future<void> pump(
    WidgetTester tester,
    ExecutionEnv env, [
    DriveSyncController? controller,
  ]) async {
    if (controller != null) addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildFaTheme(
          direction: FaVisualDirection.glass,
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: FileBrowser(env: env, driveSyncController: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  test('the mount backing folder predicate is the mount root only', () {
    // The «drive» folder at the root IS the cloud mount itself; a user
    // folder of the same name deeper in the tree must keep showing.
    expect(isDriveMountRoot(DrivePath.parse('/drive')), isTrue);
    expect(isDriveMountRoot(DrivePath.parse('/drive/sessions')), isFalse);
    expect(isDriveMountRoot(null), isFalse);
  });

  testWidgets('stock Files has no cloud action, status row or provider', (
    tester,
  ) async {
    await pump(tester, MemoryExecutionEnv());
    expect(find.byKey(const ValueKey('fileBrowserDriveSync')), findsNothing);
    expect(
      find.byKey(const ValueKey('fileBrowserDriveSyncStatus')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('driveQuotaBar')), findsNothing);
  });

  testWidgets('injected controller exposes syncing state and pending count', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    final controller = await makeDriveStatusController(
      env: env,
      status: DriveSyncStatus.syncing,
    );
    await pump(tester, env, controller);
    expect(
      find.byKey(const ValueKey('fileBrowserDriveSyncStatus')),
      findsOneWidget,
    );
    expect(find.text('Syncing'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('fileBrowserDrivePending')),
      findsOneWidget,
    );
    expect(find.text('1'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('fileBrowserDriveSyncStatus')));
    await tester.pumpAndSettle();
    // The status row is the sync action; provider failure is surfaced, never
    // silently treated as a successful upload.
    expect(controller.lastError, isNotNull);
  });

  testWidgets('Files renders live Drive used space only when available', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    final withQuota = await makeDriveStatusController(
      env: env,
      status: DriveSyncStatus.synced,
      quotaReader: () async => const DriveQuota(used: 1024, limit: 2048),
    );
    await pump(tester, env, withQuota);
    expect(find.byKey(const ValueKey('driveQuotaBar')), findsOneWidget);
    expect(find.text('1.0 KB of 2.0 KB used'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      0.5,
    );
  });

  test('identity updates advance only the auth-generation fence', () async {
    final env = MemoryExecutionEnv();
    final controller = await makeDriveStatusController(
      env: env,
      status: DriveSyncStatus.synced,
    );
    var notifications = 0;
    controller.addListener(() => notifications++);
    expect(
      () => controller.updateIdentity(
        const CloudIdentity(
          tenantId: 'tenant-test',
          subject: 'subject-test',
          deviceId: 'device-test',
          authGeneration: 0,
        ),
      ),
      throwsArgumentError,
    );
    const next = CloudIdentity(
      tenantId: 'tenant-test',
      subject: 'subject-test',
      deviceId: 'device-test',
      authGeneration: 2,
    );
    controller.updateIdentity(next);
    expect(controller.identity, next);
    expect(controller.overallState.status, DriveSyncStatus.localOnly);
    expect(controller.lastError, isNull);
    expect(notifications, 1);
  });

  testWidgets('quota and inactive-plan states remain explicit in Files', (
    tester,
  ) async {
    for (final (status, label) in [
      (DriveSyncStatus.quotaExceeded, 'Drive quota exceeded'),
      (DriveSyncStatus.planInactive, 'Drive plan inactive'),
      (DriveSyncStatus.providerReauthRequired, 'Drive sign-in required'),
    ]) {
      final env = MemoryExecutionEnv();
      final controller = await makeDriveStatusController(
        env: env,
        status: status,
      );
      await pump(tester, env, controller);
      expect(find.text(label), findsOneWidget);
    }
  });

  testWidgets('cloud-only uploads appear after a sync refresh', (tester) async {
    final inner = MemoryExecutionEnv();
    final store = MemoryDriveSyncStore();
    final engine = DriveSyncEngine(
      provider: NoopDriveProvider(),
      store: store,
      env: inner,
    );
    final env = HydratingEnv(
      inner: inner,
      engine: engine,
      scope: testDriveScope,
      identity: testDriveIdentity,
      sandboxRoot: '/',
    );
    final controller = DriveSyncController(
      engine: engine,
      scope: testDriveScope,
      initialIdentity: testDriveIdentity,
      autoLoad: false,
    );
    await pump(tester, env, controller);
    expect(find.text('uploads'), findsNothing);

    final path = DrivePath.parse('/drive/uploads/picture.png');
    await store.save(
      DriveWorkspaceSnapshot.empty(testDriveScope.mountKey).copyWith(
        files: {
          path.absolute: DriveFileState(
            collisionKey: path.collisionKey,
            localRevision: 1,
            remoteSha256: 'remote',
            contentLocal: false,
          ),
        },
      ),
      expectedStorageRevision: 0,
    );
    await controller.refresh();
    final direct = await env.listDir('/');
    expect(direct.getOrThrow().map((info) => info.name), contains('uploads'));
    await tester.pumpAndSettle();

    expect(find.text('uploads'), findsOneWidget);
  });

  testWidgets('stock Files retains the manual conflict state', (tester) async {
    final env = MemoryExecutionEnv();
    final controller = await makeDriveStatusController(
      env: env,
      status: DriveSyncStatus.conflict,
    );
    await pump(tester, env, controller);
    expect(find.text('Conflict — choose a version'), findsOneWidget);
  });

  testWidgets('auto Files shows sync status, never a version-choice prompt', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    final controller = await makeDriveStatusController(
      env: env,
      status: DriveSyncStatus.conflict,
      autoResolve: true,
      autoResolution: 'session records merged; divergent payloads backed up',
    );
    await pump(tester, env, controller);
    expect(find.text('Conflict — choose a version'), findsNothing);
    expect(find.text('Syncing'), findsOneWidget);
    expect(
      find.text('session records merged; divergent payloads backed up'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('driveConflictUseRemote')), findsNothing);
    expect(find.byKey(const ValueKey('driveConflictKeepLocal')), findsNothing);
  });
}
