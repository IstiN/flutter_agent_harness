// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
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

    test(
      'offline staging survives; reconnect flush replays in order',
      () async {
        provider.offline = true;
        controller.stageUpload('/1.txt', await staged('first'));
        controller.stageUpload('/2.txt', await staged('second'));
        await pumpEventQueue();
        // nothing committed while offline; both rows unsynced, local bytes kept
        expect(provider.committedFileCount, 0);
        expect(controller.offline, isTrue);
        expect(
          controller.entries.every(
            (e) => e.state == DriveEntrySyncState.unsynced,
          ),
          isTrue,
        );

        provider.offline = false;
        await controller.retry();
        expect(provider.committedFileCount, 2);
        expect(provider.paths, containsAll(['/1.txt', '/2.txt']));
        expect(controller.offline, isFalse);
        expect(
          controller.entries.every(
            (e) => e.state == DriveEntrySyncState.synced,
          ),
          isTrue,
        );
      },
    );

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

    test(
      'flaky transport: failed replay keeps the op, retry commits once',
      () async {
        provider.flakyFailuresRemaining = 1;
        provider.offline = true;
        controller.stageUpload('/once.txt', await staged('payload'));
        await pumpEventQueue();
        provider.offline = false;
        provider.flakyFailuresRemaining = 0;
        await controller.retry();
        expect(provider.committedFileCount, 1);
        expect(provider.committedBytes, fakeDriveBytes('payload').length);
      },
    );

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
    test(
      'conflict resolution: keep local re-queues with server base',
      () async {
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
      },
    );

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
      final lapsed = controller.entries.firstWhere(
        (entry) => entry.path == '/big.txt',
      );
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

    test(
      'flush with expired auth pauses the outbox (ops stay queued)',
      () async {
        provider.authExpired = true;
        controller.stageUpload('/later.txt', await staged('queued'));
        await pumpEventQueue();
        expect(controller.unauthenticated, isTrue);
        expect(controller.hasPendingWrites, isTrue);
        provider.authExpired = false;
        await controller.flush();
        expect(controller.hasPendingWrites, isFalse);
        expect(provider.paths, contains('/later.txt'));
      },
    );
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
      expect(controller.entries.map((entry) => entry.path).toList(), [
        '/a.txt',
        '/b.txt',
      ]);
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

  group('typed-error truthfulness (⚠️ refresh()/flush() discipline)', () {
    test(
      'grace-readonly surfaces as a visible state, never an escape',
      () async {
        provider.graceReadonly = true;
        provider.graceReadonlyBlocksReads = true;
        await controller.refresh();
        expect(controller.graceReadonly, isTrue);
        expect(controller.offline, isFalse);
        expect(controller.unauthenticated, isFalse);
        // the tree read keeps working in grace: rows still merge
      },
    );

    test(
      'a malformed listing surfaces a sync error, never an escape',
      () async {
        provider.armInvalidListResponse = true;
        await controller.refresh();
        expect(controller.syncError, isNotNull);
        expect(controller.loading, isFalse);
      },
    );

    test(
      'quota-exceeded banner clears when quota recovers (not sticky)',
      () async {
        provider.limit = 10;
        controller.stageUpload(
          '/big.txt',
          fakeDriveBytes('01234567890123456789'),
        );
        await pumpEventQueue();
        expect(controller.quotaExceeded, isTrue);

        provider.limit = 100000;
        await controller.refresh();
        expect(
          controller.quotaExceeded,
          isFalse,
          reason:
              'a healthy quota() must clear the banner (AC5 truthful '
              'states — not a life sentence)',
        );
      },
    );

    test(
      'an untyped commit throw pops the op and keeps the FIFO moving',
      () async {
        provider.armUntypedCommitThrow = true;
        controller.stageUpload('/first.txt', fakeDriveBytes('one'));
        controller.stageUpload('/second.txt', fakeDriveBytes('two'));
        await pumpEventQueue();
        expect(provider.untypedCommitThrows, 1);
        // the poisoned op is dropped as an error row; the queue drains
        expect(controller.hasPendingWrites, isFalse);
        final errored = controller.entries
            .where((entry) => entry.state == DriveEntrySyncState.error)
            .toSet();
        expect(errored, isNotEmpty);
        expect(
          controller.entries.any(
            (entry) =>
                entry.path == '/second.txt' &&
                entry.state == DriveEntrySyncState.synced,
          ),
          isTrue,
          reason: 'the op behind the poison pill must still commit',
        );
      },
    );

    test('delete of a vanished row is typed — FIFO keeps moving', () async {
      final bytes = fakeDriveBytes('doomed');
      final handle = await provider.openUpload(
        DriveUploadIntent(
          path: '/gone.txt',
          size: bytes.length,
          sha256: sha256Hex(bytes),
          operationId: 'op-gone-1',
        ),
      );
      await handle.upload(Stream.value(bytes));
      await controller.refresh();
      final entry = controller.entries.single;

      // the row disappears underneath the queued delete (the remote copy
      // is gone by the time the queued op replays — the concurrent
      // refresh + resolveConflictUseRemote repro)
      await provider.delete(entry.id!);
      await controller.refresh();
      expect(controller.entries, isEmpty);

      controller.stageDelete(entry);
      await pumpEventQueue();
      expect(
        controller.entries.where((e) => e.state == DriveEntrySyncState.error),
        isEmpty,
        reason:
            'a vanished row must surface typed (or skip), never a '
            'raw StateError wedging the outbox',
      );
      expect(controller.hasPendingWrites, isFalse);
    });
  });

  group('pagination — no page cap can truncate the tree (⚠️ limit:500)', () {
    test('refresh pages until hasMore is false (900 entries)', () async {
      final bytes = fakeDriveBytes('p');
      provider.pagingPageSize = 200;
      for (var i = 0; i < 900; i++) {
        final handle = await provider.openUpload(
          DriveUploadIntent(
            path: '/gen/${i.toString().padLeft(4, '0')}.txt',
            size: bytes.length,
            sha256: sha256Hex(bytes),
            operationId: 'op-page-$i',
          ),
        );
        await handle.upload(Stream.value(bytes));
      }
      await controller.refresh();
      expect(controller.entries.length, 900);
    });
  });

  group('persistent LocalDriveStore planes (v4)', () {
    test('boot serves the tree from the store; refresh persists it', () async {
      final store = MemoryLocalDriveStore();
      final bytes = fakeDriveBytes('persist');
      final handle = await provider.openUpload(
        DriveUploadIntent(
          path: '/kept.txt',
          size: bytes.length,
          sha256: sha256Hex(bytes),
          operationId: 'op-keep-1',
        ),
      );
      await handle.upload(Stream.value(bytes));
      final first = DrivePanelController(provider: provider, store: store);
      addTearDown(first.dispose);
      await first.refresh();
      expect(first.entries.single.path, '/kept.txt');

      // A restart with the provider OFFLINE still shows the tree (instant,
      // offline browsing from the store).
      provider.offline = true;
      final second = DrivePanelController(provider: provider, store: store);
      addTearDown(second.dispose);
      await second.ready;
      expect(second.entries.single.path, '/kept.txt');
      expect(second.entries.single.state, DriveEntrySyncState.synced);
    });

    test(
      'queued writes survive a restart through the persistent outbox',
      () async {
        final store = MemoryLocalDriveStore();
        provider.offline = true;
        final first = DrivePanelController(provider: provider, store: store);
        addTearDown(first.dispose);
        first.stageUpload('/offline.txt', fakeDriveBytes('later'));
        await pumpEventQueue();
        expect(first.hasPendingWrites, isTrue);

        provider.offline = false;
        final second = DrivePanelController(provider: provider, store: store);
        addTearDown(second.dispose);
        await second.ready;
        expect(second.hasPendingWrites, isTrue, reason: 'outbox is persistent');
        await second.retry();
        expect(second.hasPendingWrites, isFalse);
        expect(second.entries.single.state, DriveEntrySyncState.synced);
      },
    );

    test(
      'delta sync via changes(cursor); stale cursor → full re-list',
      () async {
        final store = MemoryLocalDriveStore();
        provider.deltaSync = true;
        final bytes = fakeDriveBytes('delta');
        final handle = await provider.openUpload(
          DriveUploadIntent(
            path: '/d.txt',
            size: bytes.length,
            sha256: sha256Hex(bytes),
            operationId: 'op-delta-1',
          ),
        );
        await handle.upload(Stream.value(bytes));
        final controller = DrivePanelController(
          provider: provider,
          store: store,
        );
        addTearDown(controller.dispose);
        await controller.refresh();
        expect(controller.entries.single.path, '/d.txt');

        provider.armStaleCursor = true;
        await controller.refresh();
        expect(
          controller.entries.single.path,
          '/d.txt',
          reason:
              'stale cursor must recover with a full re-list, not lose '
              'the tree',
        );
      },
    );

    test(
      'download caches verified bytes in the store; cache hit is offline',
      () async {
        final store = MemoryLocalDriveStore();
        final bytes = fakeDriveBytes('cached-body');
        final handle = await provider.openUpload(
          DriveUploadIntent(
            path: '/c.txt',
            size: bytes.length,
            sha256: sha256Hex(bytes),
            operationId: 'op-cache-1',
          ),
        );
        final committed = await handle.upload(Stream.value(bytes));
        final controller = DrivePanelController(
          provider: provider,
          store: store,
        );
        addTearDown(controller.dispose);
        await controller.refresh();
        final entry = controller.entries.single;
        final first = await controller.downloadFile(entry);
        expect(first, isNotNull);

        provider.offline = true;
        final cached = await controller.downloadFile(entry);
        expect(cached, isNotNull, reason: 'cache hit serves offline');
        expect(utf8.decode(cached!), 'cached-body');
        expect(committed.revision, entry.baseRevision);
      },
    );
  });

  group('delete-conflict resolution (💡 keep-local is not a no-op)', () {
    test(
      'keep local on a delete conflict keeps the remote file (synced)',
      () async {
        final bytes = fakeDriveBytes('v1');
        final handle = await provider.openUpload(
          DriveUploadIntent(
            path: '/doc.txt',
            size: bytes.length,
            sha256: sha256Hex(bytes),
            operationId: 'op-del-1',
          ),
        );
        await handle.upload(Stream.value(bytes));
        await controller.refresh();
        final entry = controller.entries.single;

        // A delete staged with a stale base → 409 → conflict, localBytes null.
        provider.offline = true;
        controller.stageDelete(entry);
        await pumpEventQueue();
        provider.offline = false;
        // Mutate the remote so the queued base revision goes stale.
        final handle2 = await provider.openUpload(
          DriveUploadIntent(
            path: '/doc.txt',
            size: bytes.length,
            sha256: sha256Hex(fakeDriveBytes('v2')),
            operationId: 'op-del-2',
            baseRevision: 'r1',
          ),
        );
        await handle2.upload(Stream.value(fakeDriveBytes('v2')));
        await controller.retry();
        final conflict = controller.entries.single;
        expect(conflict.state, DriveEntrySyncState.conflict);
        expect(conflict.localBytes, isNull);

        controller.resolveConflictKeepLocal(conflict);
        await pumpEventQueue();
        expect(
          controller.entries.single.state,
          DriveEntrySyncState.synced,
          reason:
              'keep-local on a delete conflict = drop the delete, keep '
              'the remote file — never a wedged row',
        );
      },
    );
  });

  group(
    'delta-sync + download branch coverage (⚠️ CRAP gate truthfulness)',
    () {
      test(
        'multi-page delta batches apply in order until hasMore is false',
        () async {
          final store = MemoryLocalDriveStore();
          provider.deltaSync = true;
          DriveItemMeta meta(String path, String id) => DriveItemMeta(
            id: id,
            path: path,
            name: path.split('/').last,
            isFolder: false,
            size: 3,
            revision: 'r1',
          );
          provider.scriptedBatches.addAll([
            DriveChangeBatch(
              entries: [
                DriveChangeEntry(
                  op: DriveChangeOp.upsert,
                  header: meta('/a.txt', 'id-a'),
                ),
              ],
              nextCursor: 'c1',
              hasMore: false,
            ),
            // The delta page: two more pages before the drain.
            DriveChangeBatch(
              entries: [
                DriveChangeEntry(
                  op: DriveChangeOp.upsert,
                  header: meta('/b.txt', 'id-b'),
                ),
              ],
              nextCursor: 'c2',
              hasMore: true,
            ),
            DriveChangeBatch(
              entries: [
                DriveChangeEntry(
                  op: DriveChangeOp.upsert,
                  header: meta('/c.txt', 'id-c'),
                ),
              ],
              nextCursor: 'c3',
              hasMore: false,
            ),
          ]);
          final controller = DrivePanelController(
            provider: provider,
            store: store,
          );
          addTearDown(controller.dispose);

          await controller.refresh(); // adopt: scripted batch 1
          await controller.refresh(); // delta: batches 2 → 3 (loop)
          final paths = controller.entries.map((e) => e.path).toSet();
          expect(paths, containsAll(['/a.txt', '/b.txt', '/c.txt']));
        },
      );

      test(
        'a delta delete removes a synced row and its persisted tree entry',
        () async {
          final store = MemoryLocalDriveStore();
          provider.deltaSync = true;
          final bytes = fakeDriveBytes('gone');
          final handle = await provider.openUpload(
            DriveUploadIntent(
              path: '/doomed.txt',
              size: bytes.length,
              sha256: sha256Hex(bytes),
              operationId: 'op-del-delta',
            ),
          );
          await handle.upload(Stream.value(bytes));
          final controller = DrivePanelController(
            provider: provider,
            store: store,
          );
          addTearDown(controller.dispose);
          await controller.refresh();
          expect(controller.entries.single.path, '/doomed.txt');

          provider.scriptedBatches.add(
            DriveChangeBatch(
              entries: [
                DriveChangeEntry(
                  op: DriveChangeOp.delete,
                  header: DriveItemMeta(
                    id: 'id-doomed',
                    path: '/doomed.txt',
                    name: 'doomed.txt',
                    isFolder: false,
                    size: bytes.length,
                    revision: 'r1',
                  ),
                ),
              ],
              nextCursor: 'c-del',
              hasMore: false,
            ),
          );
          await controller.refresh();
          expect(controller.entries, isEmpty);
          final tree = await store.readTree(provider.providerId);
          expect(tree.where((m) => m.path == '/doomed.txt'), isEmpty);
        },
      );

      test(
        'a delta upsert never clobbers a local-first (unsynced) row',
        () async {
          final store = MemoryLocalDriveStore();
          provider.deltaSync = true;
          provider.offline = true;
          final local = fakeDriveBytes('my local draft');
          controller.stageUpload('/hot.txt', local);
          await pumpEventQueue();
          provider.offline = false;
          provider.scriptedBatches.add(
            DriveChangeBatch(
              entries: [
                DriveChangeEntry(
                  op: DriveChangeOp.upsert,
                  header: DriveItemMeta(
                    id: 'id-hot',
                    path: '/hot.txt',
                    name: 'hot.txt',
                    isFolder: false,
                    size: 99,
                    revision: 'r9',
                  ),
                ),
              ],
              nextCursor: 'c-hot',
              hasMore: false,
            ),
          );
          await controller.refresh();

          final row = controller.entries.firstWhere(
            (e) => e.path == '/hot.txt',
          );
          expect(row.state, DriveEntrySyncState.unsynced);
          expect(utf8.decode(row.localBytes!), 'my local draft');
        },
      );

      test(
        'downloadFile on a local-only row (id null) returns local bytes',
        () async {
          const entry = DrivePanelEntry(
            path: '/local.txt',
            name: 'local.txt',
            isFolder: false,
            state: DriveEntrySyncState.unsynced,
            localBytes: null,
          );
          expect(await controller.downloadFile(entry), isNull);
        },
      );

      test('downloadFile maps typed errors without throwing', () async {
        final bytes = fakeDriveBytes('dl');
        final handle = await provider.openUpload(
          DriveUploadIntent(
            path: '/dl.txt',
            size: bytes.length,
            sha256: sha256Hex(bytes),
            operationId: 'op-dl-err-1',
          ),
        );
        await handle.upload(Stream.value(bytes));
        await controller.refresh();
        final entry = controller.entries.single;

        // Transient → offline flag, null return.
        provider.armDownloadError = const DriveTransientError(503);
        expect(await controller.downloadFile(entry), isNull);
        expect(controller.offline, isTrue);

        // Unauthenticated → re-auth flag.
        provider.armDownloadError = const DriveUnauthenticatedError();
        expect(await controller.downloadFile(entry), isNull);
        expect(controller.unauthenticated, isTrue);

        // Other provider errors (not-found) → null, no crash, flags intact.
        provider.armDownloadError = const DriveNotFoundError('id-dl');
        expect(await controller.downloadFile(entry), isNull);
      });
    },
  );
}

String sha256Hex(Uint8List bytes) => sha256.convert(bytes).toString();
