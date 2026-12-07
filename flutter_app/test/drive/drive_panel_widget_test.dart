// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/services/drive/drive_panel_controller.dart';
import 'package:fa/ui/widgets/drive_panel.dart';
import 'package:fa_ui/fa_ui.dart' show FaVisualDirection, buildFaTheme;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_scripted_drive_provider.dart';

/// Non-golden widget coverage for the drive panel rows and chips
/// (gh-2573 CI: `_DriveRow.build` / `_DriveSyncChip.build` were the CRAP
/// gate's zero-coverage functions — the golden suite runs on macOS only,
/// so the Linux coverage shards never rendered a single row). The truthful
/// chips (synced/unsynced/conflict/error), folder/file rows, the download
/// affordance and the conflict-row banner variants are pinned here; the
/// controller-side state machines live in `drive_panel_controller_test.dart`.
void main() {
  late FakeScriptedDriveProvider provider;

  setUp(() {
    provider = FakeScriptedDriveProvider(limit: 1 << 30);
  });

  Future<DrivePanelController> seeded() async {
    final bytes = fakeDriveBytes('w');
    final handle = await provider.openUpload(
      DriveUploadIntent(
        path: '/a.txt',
        size: bytes.length,
        sha256: sha256.convert(bytes).toString(),
        operationId: 'op-widget-a',
      ),
    );
    await handle.upload(Stream.value(bytes));
    final controller = DrivePanelController(provider: provider);
    await controller.refresh();
    return controller;
  }

  Future<void> pumpPanel(
    WidgetTester tester,
    DrivePanelController controller, {
    Future<bool> Function(String, Uint8List)? onDownloaded,
  }) async {
    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildFaTheme(
          direction: FaVisualDirection.glass,
          brightness: Brightness.light,
        ),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: DrivePanel(controller: controller, onDownloaded: onDownloaded),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));
  }

  testWidgets('synced rows render the synced chip with file icon and actions', (
    tester,
  ) async {
    final controller = await seeded();
    await pumpPanel(tester, controller, onDownloaded: (_, _) async => true);

    expect(find.byKey(const ValueKey('driveRow-/a.txt')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('driveChip-/a.txt-synced')),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.cloud_done_outlined), findsOneWidget);
    expect(find.byIcon(Icons.insert_drive_file_outlined), findsOneWidget);
    expect(find.byIcon(Icons.download_outlined), findsOneWidget);
    expect(find.byIcon(Icons.delete_outline), findsOneWidget);
    controller.dispose();
  });

  testWidgets('folder rows render the folder icon without a download button', (
    tester,
  ) async {
    final controller = await seeded();
    // A server-side folder arrives through the delta plane (isFolder meta).
    provider.deltaSync = true;
    provider.scriptedBatches.add(
      DriveChangeBatch(
        entries: [
          DriveChangeEntry(
            op: DriveChangeOp.upsert,
            header: DriveItemMeta(
              id: 'id-dir',
              path: '/subdir',
              name: 'subdir',
              isFolder: true,
              size: 0,
              revision: 'r1',
            ),
          ),
        ],
        nextCursor: 'c-dir',
        hasMore: false,
      ),
    );
    await controller.refresh();
    await pumpPanel(tester, controller);

    expect(find.byIcon(Icons.folder_outlined), findsOneWidget);
    expect(find.byIcon(Icons.download_outlined), findsNothing);
    expect(
      find.byKey(const ValueKey('driveChip-/subdir-synced')),
      findsOneWidget,
    );
    controller.dispose();
  });

  testWidgets('unsynced rows render the schedule chip', (tester) async {
    final controller = await seeded();
    provider.offline = true;
    controller.stageUpload('/notes.md', fakeDriveBytes('meeting notes'));
    await tester.pump(const Duration(milliseconds: 1));
    await pumpPanel(tester, controller);

    expect(
      find.byKey(const ValueKey('driveChip-/notes.md-unsynced')),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.schedule), findsOneWidget);
    controller.dispose();
  });

  testWidgets('the download affordance forwards bytes to the shell callback', (
    tester,
  ) async {
    final controller = await seeded();
    var downloadedName = '';
    Uint8List? downloadedBytes;
    await pumpPanel(
      tester,
      controller,
      onDownloaded: (name, bytes) async {
        downloadedName = name;
        downloadedBytes = bytes;
        return true;
      },
    );
    await tester.tap(find.byIcon(Icons.download_outlined));
    await tester.pump(const Duration(milliseconds: 1));
    expect(downloadedName, 'a.txt');
    expect(downloadedBytes, isNotNull);
    controller.dispose();
  });

  testWidgets('conflict rows keep both versions with the conflict chip', (
    tester,
  ) async {
    final controller = await seeded();
    // The golden-test recipe: stage a local edit offline, advance the
    // server past the staged base, then replay → 409 → the both-versions
    // row renders the conflict chip.
    provider.offline = true;
    controller.stageUpload('/a.txt', fakeDriveBytes('my local draft'));
    await tester.pump(const Duration(milliseconds: 1));
    provider.offline = false;
    final rival = fakeDriveBytes('rival server edit');
    final handle = await provider.openUpload(
      DriveUploadIntent(
        path: '/a.txt',
        size: rival.length,
        sha256: sha256.convert(rival).toString(),
        operationId: 'op-widget-c',
        baseRevision: 'r1',
      ),
    );
    await handle.upload(Stream.value(rival));
    await controller.flush();
    await pumpPanel(tester, controller);

    expect(controller.entries.single.state, DriveEntrySyncState.conflict);
    expect(find.byIcon(Icons.rule), findsOneWidget);
    expect(
      find.byKey(const ValueKey('driveChip-/a.txt-conflict')),
      findsOneWidget,
    );
    controller.dispose();
  });

  testWidgets('error rows surface the error chip (poisoned op → error state)', (
    tester,
  ) async {
    final controller = await seeded();
    provider.offline = true;
    provider.armUntypedCommitThrow = true;
    controller.stageUpload('/bad.bin', fakeDriveBytes('poison'));
    await tester.pump(const Duration(milliseconds: 1));
    provider.offline = false;
    await controller.flush();
    await pumpPanel(tester, controller);

    final states = controller.entries.map((e) => e.state.name).toSet();
    expect(states, contains('error'));
    expect(find.byIcon(Icons.error_outline), findsOneWidget);
    controller.dispose();
  });
}
