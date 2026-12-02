/// Golden (screenshot) tests for the drive panel (gh-2573):
/// `lib/ui/widgets/drive_panel.dart` — the local-first file list with
/// sync-state chips, the both-versions conflict row, the quota bar and
/// the truthful banners (offline / quota-exceeded).
///
/// States are staged through the scripted fake provider
/// (`test/drive/fake_scripted_drive_provider.dart`) — no network, no
/// clock (the panel renders no timestamps), fully deterministic.
library;

import 'package:fa/services/drive/drive_panel_controller.dart';
import 'package:fa/ui/widgets/drive_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';

import '../drive/fake_scripted_drive_provider.dart';
import 'golden_test_helper.dart';

var _seedCounter = 0;

/// Seeds a committed server file through the provider seam directly
/// (openUpload → upload), bypassing the controller outbox.
Future<void> _seed(
  FakeScriptedDriveProvider provider,
  String path,
  String text, {
  String? baseRevision,
}) async {
  final bytes = fakeDriveBytes(text);
  final id = 'golden-seed-${_seedCounter++}';
  final handle = await provider.openUpload(
    DriveUploadIntent(
      path: path,
      size: bytes.length,
      sha256: sha256.convert(bytes).toString(),
      operationId: id,
      baseRevision: baseRevision,
    ),
  );
  await handle.upload(Stream.value(bytes));
}

Future<DrivePanelController> _controller(
  FakeScriptedDriveProvider provider,
) async {
  final controller = DrivePanelController(provider: provider);
  await controller.refresh();
  return controller;
}

Future<void> _pump(WidgetTester tester, DrivePanelController controller) async {
  await pumpGolden(
    tester,
    DrivePanel(controller: controller, onUpload: () {}),
    size: goldenSizeWide,
  );
}

void main() {
  setUpAll(ensureGoldenFonts);

  testWidgets('drive panel — empty state with quota bar', (tester) async {
    final provider = FakeScriptedDriveProvider(limit: 1024 * 1024 * 1024);
    final controller = await _controller(provider);
    await _pump(tester, controller);
    await expectGolden(tester, 'drive_panel_empty');
    controller.dispose();
  });

  testWidgets('drive panel — list rows with sync-state chips', (
    tester,
  ) async {
    final provider = FakeScriptedDriveProvider(limit: 1024 * 1024 * 1024);
    final controller = await _controller(provider);
    await _seed(provider, '/logo.png', 'image-bytes');
    await _seed(provider, '/reports/q4-summary.xlsx', 'quarterly numbers');
    await controller.refresh();
    // One unsynced local edit staged while offline (truthful chip).
    // NOTE: `tester.pump`, not `pumpEventQueue` — the controller's flush
    // is microtask-only and pumpEventQueue never settles under FakeAsync.
    provider.offline = true;
    controller.stageUpload('/notes.md', fakeDriveBytes('meeting notes'));
    await tester.pump(const Duration(milliseconds: 1));
    await _pump(tester, controller);
    await expectGolden(tester, 'drive_panel_list');
    controller.dispose();
  });

  testWidgets('drive panel — conflict row keeps both versions', (
    tester,
  ) async {
    final provider = FakeScriptedDriveProvider(limit: 1024 * 1024 * 1024);
    final controller = await _controller(provider);
    await _seed(provider, '/conf.txt', 'server copy');
    await controller.refresh();
    // Offline stage vs a server-side advance → the both-versions row.
    provider.offline = true;
    controller.stageUpload('/conf.txt', fakeDriveBytes('my local draft'));
    await tester.pump(const Duration(milliseconds: 1));
    // the server advances r1 → r2 while the controller is offline (flip
    // online just for the direct seed, then reconnect the controller)
    provider.offline = false;
    await _seed(provider, '/conf.txt', 'rival server edit', baseRevision: 'r1');
    await controller.flush();
    await _pump(tester, controller);
    await expectGolden(tester, 'drive_panel_conflict');
    controller.dispose();
  });

  testWidgets('drive panel — offline + quota-exceeded banners', (
    tester,
  ) async {
    final provider = FakeScriptedDriveProvider(limit: 64);
    final controller = await _controller(provider);
    await _seed(provider, '/bootstrap.bin', 'seed');
    provider.offline = true;
    controller.stageUpload('/big.bin', fakeDriveBytes('way too large'));
    await tester.pump(const Duration(milliseconds: 1));
    await _pump(tester, controller);
    await expectGolden(tester, 'drive_panel_banners');
    controller.dispose();
  });

  testWidgets('drive panel — grace-readonly banner', (tester) async {
    final provider = FakeScriptedDriveProvider(limit: 1024 * 1024 * 1024);
    // Billing grace gates reads too — the banner is the truthful surface.
    provider.graceReadonly = true;
    provider.graceReadonlyBlocksReads = true;
    final controller = await _controller(provider);
    expect(controller.graceReadonly, isTrue);
    await _pump(tester, controller);
    await expectGolden(tester, 'drive_panel_grace');
    controller.dispose();
  });

  testWidgets('drive panel — sync-error banner', (tester) async {
    final provider = FakeScriptedDriveProvider(limit: 1024 * 1024 * 1024);
    // A malformed backend listing → typed invalid response → the sync
    // error banner (never an escape, never a silent stale panel).
    provider.armInvalidListResponse = true;
    final controller = await _controller(provider);
    expect(controller.syncError, isNotNull);
    await _pump(tester, controller);
    await expectGolden(tester, 'drive_panel_sync_error');
    controller.dispose();
  });

  testWidgets('drive panel — delete-conflict banner keeps the row', (
    tester,
  ) async {
    final provider = FakeScriptedDriveProvider(limit: 1024 * 1024 * 1024);
    final controller = await _controller(provider);
    await _seed(provider, '/doc.txt', 'server copy');
    await controller.refresh();
    // A delete staged with a stale base → 409 → conflict with NO local
    // bytes — the delete-banner variant (never imply a local copy).
    provider.offline = true;
    final entry = controller.entries.single;
    controller.stageDelete(entry);
    await tester.pump(const Duration(milliseconds: 1));
    provider.offline = false;
    await _seed(provider, '/doc.txt', 'rival server edit', baseRevision: 'r1');
    await controller.flush();
    final conflict = controller.entries.single;
    expect(conflict.state, DriveEntrySyncState.conflict);
    expect(conflict.localBytes, isNull);
    await _pump(tester, controller);
    await expectGolden(tester, 'drive_panel_delete_conflict');
    controller.dispose();
  });

  testWidgets('drive panel — Russian locale', (tester) async {
    final provider = FakeScriptedDriveProvider(limit: 1024 * 1024 * 1024);
    final controller = await _controller(provider);
    await _seed(provider, '/reports/q4-summary.xlsx', 'quarterly numbers');
    await controller.refresh();
    provider.offline = true;
    controller.stageUpload('/заметки.md', fakeDriveBytes('заметки'));
    await tester.pump(const Duration(milliseconds: 1));
    await pumpGolden(
      tester,
      DrivePanel(controller: controller, onUpload: () {}),
      size: goldenSizeWide,
      locale: const Locale('ru'),
    );
    await expectGolden(tester, 'drive_panel_ru');
    controller.dispose();
  });
}
