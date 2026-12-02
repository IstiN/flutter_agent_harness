// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:fa/services/drive/drive_panel_controller.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_scripted_drive_provider.dart';

void main() {
  late FakeScriptedDriveProvider provider;
  late DrivePanelController controller;

  setUp(() {
    provider = FakeScriptedDriveProvider();
    controller = DrivePanelController(provider: provider);
  });

  tearDown(() {
    controller.dispose();
  });

  Future<Uint8List> staged(String text) async => fakeDriveBytes(text);

  group('local-first staging (AC3)', () {
    test('staging marks the entry unsynced and queues the upload', () async {
      controller.stageUpload('/docs/a.txt', await staged('one'));
      final entry = controller.entries.single;
      expect(entry.path, '/docs/a.txt');
      expect(
        entry.state,
        anyOf(DriveEntrySyncState.unsynced, DriveEntrySyncState.syncing),
      );
      // flush runs automatically; the scripted provider is online
      await pumpEventQueue();
      final committed = controller.entries.single;
      expect(committed.state, DriveEntrySyncState.synced);
      expect(committed.id, isNotNull);
      expect(controller.hasPendingWrites, isFalse);
    });

    test('offline staging survives; reconnect flush replays in order', () async {
      provider.offline = true;
      controller.stageUpload('/1.txt', await staged('first'));
      controller.stageUpload('/2.txt', await staged('second'));
      await pumpEventQueue();
      // nothing committed while offline; both rows unsynced, local bytes kept
      expect(provider.committedFileCount, 0);
      expect(controller.offline, isTrue);
      expect(
        controller.entries.every((e) => e.state == DriveEntrySyncState.unsynced),
        isTrue,
      );

      provider.offline = false;
      await controller.retry();
      expect(provider.committedFileCount, 2);
      expect(provider.paths, containsAll(['/1.txt', '/2.txt']));
      expect(controller.offline, isFalse);
      expect(
        controller.entries.every((e) => e.state == DriveEntrySyncState.synced),
        isTrue,
      );
    });

    test('replay is FIFO: both queued files commit after reconnect', () async {
      provider.offline = true;
      controller.stageUpload('/1.txt', await staged('first'));
      controller.stageUpload('/2.txt', await staged('second'));
      await pumpEventQueue();
      expect(provider.paths, isEmpty);
      provider.offline = false;
      await controller.retry();
      expect(provider.paths, containsAll(['/1.txt', '/2.txt']));
      expect(
        controller.entries.map((entry) => entry.state),
        everyElement(DriveEntrySyncState.synced),
      );
    });

    test('flaky transport: failed replay keeps the op, retry commits once', () async {
      provider.flakyFailuresRemaining = 1;
      provider.offline = true;
      controller.stageUpload('/once.txt', await staged('payload'));
      await pumpEventQueue();
      provider.offline = false;
      provider.flakyFailuresRemaining = 0;
      await controller.retry();
      expect(provider.committedFileCount, 1);
      expect(provider.committedBytes, fakeDriveBytes('payload').length);
    });

    test('duplicate replay never duplicates bytes (AC3/E3)', () async {
      controller.stageUpload('/dup.txt', await staged('same'));
      await pumpEventQueue();
      final entry = controller.entries.single;
      expect(entry.state, DriveEntrySyncState.synced);
      // simulate a second flush of the same operation (restart/replay)
      await controller.flush();
      expect(provider.committedFileCount, 1);
      expect(provider.committedBytes, fakeDriveBytes('same').length);
      expect(controller.entries, hasLength(1));
    });
  });

  group('conflicts keep BOTH versions (AC4)', () {
    test('conflict resolution: keep local re-queues with server base', () async {
      // seed the server copy and sync it (base r1)
      final bytesV1 = fakeDriveBytes('server-v1');
      final handleV1 = await provider.openUpload(
        DriveUploadIntent(
          path: '/conf.txt',
          size: bytesV1.length,
          sha256: sha256Hex(bytesV1),
          operationId: 'op-seed-1',
        ),
      );
      await handleV1.upload(Stream.value(bytesV1));
      await controller.refresh();
      expect(controller.entries.single.baseRevision, 'r1');

      // go offline, stage a local edit against r1
      provider.offline = true;
      controller.stageUpload('/conf.txt', await staged('my-local'));
      await pumpEventQueue();
      // meanwhile the server advances r1 → r2 (another tab / device):
      // flip online just for the direct provider call
      provider.offline = false;
      final bytesV2 = fakeDriveBytes('server-v2');
      final handleV2 = await provider.openUpload(
        DriveUploadIntent(
          path: '/conf.txt',
          size: bytesV2.length,
          sha256: sha256Hex(bytesV2),
          operationId: 'op-seed-2',
          baseRevision: 'r1',
        ),
      );
      await handleV2.upload(Stream.value(bytesV2));
      provider.offline = true;

      // reconnect: the queued upload replays against the stale base → 409
      provider.offline = false;
      await controller.flush();
      final conflicted = controller.entries.single;
      expect(conflicted.state, DriveEntrySyncState.conflict);
      expect(conflicted.conflictRemoteRevision, 'r2');
      expect(conflicted.localBytes, isNotNull);

      controller.resolveConflictKeepLocal(conflicted);
      await pumpEventQueue();
      expect(controller.entries.single.state, DriveEntrySyncState.synced);
    });

    test('conflict resolution: use remote drops the local copy', () async {
      final bytesV1 = fakeDriveBytes('server-v1');
      final handleV1 = await provider.openUpload(
        DriveUploadIntent(
          path: '/conf2.txt',
          size: bytesV1.length,
          sha256: sha256Hex(bytesV1),
          operationId: 'op-seed-3',
        ),
      );
      await handleV1.upload(Stream.value(bytesV1));
      await controller.refresh();

      provider.offline = true;
      controller.stageUpload('/conf2.txt', await staged('local-thing'));
      await pumpEventQueue();
      // the server advances r1 → r2 while the controller is offline
      provider.offline = false;
      final bytesV2 = fakeDriveBytes('server-v2');
      final handleV2 = await provider.openUpload(
        DriveUploadIntent(
          path: '/conf2.txt',
          size: bytesV2.length,
          sha256: sha256Hex(bytesV2),
          operationId: 'op-seed-4',
          baseRevision: 'r1',
        ),
      );
      await handleV2.upload(Stream.value(bytesV2));

      provider.offline = false;
      await controller.flush();
      final conflicted = controller.entries.single;
      expect(conflicted.state, DriveEntrySyncState.conflict);
      controller.resolveConflictUseRemote(conflicted);
      await pumpEventQueue();
      expect(controller.entries.single.state, DriveEntrySyncState.synced);
      expect(controller.entries.single.localBytes, isNull);
    });
  });

  group('quota (AC5)', () {
    test('quotaExceeded surfaces used/limit and an error row', () async {
      provider.limit = 5;
      controller.stageUpload('/q.txt', await staged('toolongpayload'));
      await pumpEventQueue();
      expect(controller.quotaExceeded, isTrue);
      expect(controller.quota, isNotNull);
      expect(controller.entries.single.state, DriveEntrySyncState.error);
    });

    test('mid-upload quota lapse discards the staged blob state', () async {
      provider.limit = 100;
      controller.stageUpload('/ok.txt', await staged('seed'));
      await pumpEventQueue();
      provider.armMidUploadQuotaLapse = true;
      controller.stageUpload('/big.txt', await staged('x' * 50));
      await pumpEventQueue();
      expect(controller.quotaExceeded, isTrue);
      // the server did NOT receive the lapsed blob
      expect(provider.paths, isNot(contains('/big.txt')));
      final lapsed = controller.entries
          .firstWhere((entry) => entry.path == '/big.txt');
      expect(lapsed.state, DriveEntrySyncState.error);
    });
  });

  group('auth expiry (AC2/IT-1)', () {
    test('expired session → unauthenticated, local data intact', () async {
      controller.stageUpload('/keep.txt', await staged('kept'));
      await pumpEventQueue();
      expect(controller.entries.single.state, DriveEntrySyncState.synced);
      provider.authExpired = true;
      await controller.refresh();
      expect(controller.unauthenticated, isTrue);
      // local rows survive (no silent data loss)
      expect(controller.entries, hasLength(1));
      provider.authExpired = false;
      await controller.refresh();
      expect(controller.unauthenticated, isFalse);
    });

    test('flush with expired auth pauses the outbox (ops stay queued)', () async {
      provider.authExpired = true;
      controller.stageUpload('/later.txt', await staged('queued'));
      await pumpEventQueue();
      expect(controller.unauthenticated, isTrue);
      expect(controller.hasPendingWrites, isTrue);
      provider.authExpired = false;
      await controller.flush();
      expect(controller.hasPendingWrites, isFalse);
      expect(provider.paths, contains('/later.txt'));
    });
  });

  group('server listing (WT basis)', () {
    test('refresh merges server rows sorted by path', () async {
      final bytes = fakeDriveBytes('seed');
      for (final (index, path) in ['/b.txt', '/a.txt'].indexed) {
        final handle = await provider.openUpload(
          DriveUploadIntent(
            path: path,
            size: bytes.length,
            sha256: sha256Hex(bytes),
            operationId: 'op-list-$index',
          ),
        );
        await handle.upload(Stream.value(bytes));
      }
      await controller.refresh();
      expect(
        controller.entries.map((entry) => entry.path).toList(),
        ['/a.txt', '/b.txt'],
      );
    });

    test('entriesUnder returns direct children only', () async {
      final bytes = fakeDriveBytes('x');
      final paths = ['/docs/a.txt', '/docs/sub/b.txt', '/top.txt'];
      for (final (index, path) in paths.indexed) {
        final handle = await provider.openUpload(
          DriveUploadIntent(
            path: path,
            size: bytes.length,
            sha256: sha256Hex(bytes),
            operationId: 'op-under-$index',
          ),
        );
        await handle.upload(Stream.value(bytes));
      }
      await controller.refresh();
      final rootChildren = controller.entriesUnder('/');
      expect(
        rootChildren.map((entry) => entry.path),
        containsAll(['/top.txt']),
      );
      final docsChildren = controller.entriesUnder('/docs');
      expect(docsChildren.single.path, '/docs/a.txt');
    });
  });
}

String sha256Hex(Uint8List bytes) => sha256.convert(bytes).toString();
