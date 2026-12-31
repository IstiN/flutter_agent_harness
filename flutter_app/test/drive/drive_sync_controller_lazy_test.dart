import 'dart:typed_data';

import 'package:fa/services/cloud/drive_sync_controller.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import '../drive_sync_test_helper.dart'
    show testDriveIdentity, testDriveScope, testDrivePath;

/// gh-2618 T7 — lazy-mode triggers and the signed-out contract on
/// [DriveSyncController]: debounced flush after a captured write, pull on
/// Files-open / focus / a 60 s timer while Files is visible, and signed-out
/// = zero network with queued writes flushed after sign-in (IT-TRIG-1,
/// IT-AUTH-1 / AC8).
final class CountingProvider implements DriveSyncProvider {
  int downloadCalls = 0;
  int uploadCalls = 0;
  int deleteCalls = 0;
  int listCalls = 0;

  /// Non-null: the next matching op throws this unknown (non-drive) error —
  /// the unhandled-zone-error repro for the scheduled-arm review finding.
  Object? throwInList;
  Object? throwInUpload;
  var failUploads = 0;

  final records = <String, Uint8List>{};
  final tombstones = <String>{};

  @override
  String get providerId => 'counting';

  @override
  DriveCapabilities get capabilities => const DriveCapabilities(
    deltaCursors: true,
    conditionalWrites: true,
    revisions: true,
    hashes: true,
    move: false,
    trash: true,
    maxFileBytes: 1024 * 1024,
  );

  @override
  Future<DriveResult<List<RemoteDriveItem>>> list(DriveListRequest r) async {
    listCalls++;
    final thrown = throwInList;
    if (thrown != null) throw thrown;
    final items = <RemoteDriveItem>[];
    records.forEach((absolute, bytes) {
      final item = RemoteDriveItem(
        path: DrivePath.parse(absolute),
        revision: 'r${bytes.length}',
        sha256: cryptoSha256(bytes),
        size: bytes.length,
        modifiedAt: DateTime.utc(2026),
      );
      if (!tombstones.contains(absolute)) items.add(item);
    });
    return DriveResult.ok(items);
  }

  @override
  Future<DriveResult<RemoteDriveItem>> get(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    final bytes = records[path.absolute];
    if (bytes == null || tombstones.contains(path.absolute)) {
      return const DriveResult.failure(
        DriveProviderException(DriveErrorKind.notFound, 'missing'),
      );
    }
    return DriveResult.ok(_item(path, bytes));
  }

  @override
  Future<DriveResult<RemoteDriveDownload>> download(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    downloadCalls++;
    final bytes = records[path.absolute];
    if (bytes == null || tombstones.contains(path.absolute)) {
      return const DriveResult.failure(
        DriveProviderException(DriveErrorKind.notFound, 'missing'),
      );
    }
    return DriveResult.ok(
      RemoteDriveDownload(item: _item(path, bytes), bytes: bytes),
    );
  }

  @override
  Future<DriveResult<RemoteDriveItem>> upload(DriveUploadRequest r) async {
    uploadCalls++;
    final thrown = throwInUpload;
    if (thrown != null) throw thrown;
    if (failUploads > 0) {
      failUploads--;
      return const DriveResult.failure(
        DriveProviderException(DriveErrorKind.transient, 'temporary outage'),
      );
    }
    records[r.path.absolute] = r.bytes;
    tombstones.remove(r.path.absolute);
    return DriveResult.ok(_item(r.path, r.bytes));
  }

  @override
  Future<DriveResult<RemoteDriveItem>> delete(DriveDeleteRequest r) async {
    deleteCalls++;
    tombstones.add(r.path.absolute);
    return DriveResult.ok(_item(r.path, Uint8List(0), deleted: true));
  }

  @override
  Future<DriveResult<DriveChangesPage>> changes(DriveChangesRequest r) async {
    final page = await list(
      DriveListRequest(scope: r.scope, path: DrivePath.parse('/drive')),
    );
    return DriveResult.ok(
      DriveChangesPage(
        items: page.valueOrNull ?? const [],
        nextCursor: 'c-$listCalls',
      ),
    );
  }

  RemoteDriveItem _item(
    DrivePath path,
    Uint8List bytes, {
    bool deleted = false,
  }) => RemoteDriveItem(
    path: path,
    revision: 'r${records[path.absolute]?.length ?? 0}',
    sha256: cryptoSha256(bytes),
    size: bytes.length,
    modifiedAt: DateTime.utc(2026),
    deleted: deleted,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Uint8List bytesOf(String text) => Uint8List.fromList(text.codeUnits);

  Future<
    (
      DriveSyncController,
      DriveSyncEngine,
      CountingProvider,
      MemoryDriveSyncStore,
    )
  >
  makeController({
    Duration flushDebounce = const Duration(milliseconds: 20),
    Duration pullInterval = const Duration(milliseconds: 30),
    Duration retryDelay = const Duration(milliseconds: 20),
    Future<DriveQuota> Function()? quotaReader,
    double Function()? retryJitter,
  }) async {
    final provider = CountingProvider();
    final store = MemoryDriveSyncStore();
    var operationIds = 0;
    final engine = DriveSyncEngine(
      provider: provider,
      store: store,
      env: MemoryExecutionEnv(),
      mode: DriveSyncMode.lazy,
      operationId: () => 'op-ctrl-${store.hashCode}-${++operationIds}',
    );
    final controller = DriveSyncController(
      engine: engine,
      scope: testDriveScope,
      initialIdentity: testDriveIdentity,
      autoLoad: false,
      flushDebounce: flushDebounce,
      pullInterval: pullInterval,
      retryDelay: retryDelay,
      retryJitter: retryJitter,
      quotaReader: quotaReader,
    );
    return (controller, engine, provider, store);
  }

  test(
    'scheduleFlush debounces a captured write into one flush (IT-TRIG-1)',
    () async {
      final (controller, engine, provider, _) = await makeController();
      addTearDown(controller.dispose);

      await controller.enqueueUpload(testDrivePath, bytesOf('one'));
      controller
        ..scheduleFlush()
        ..scheduleFlush()
        ..scheduleFlush();
      expect(
        provider.uploadCalls,
        0,
        reason: 'the debounce window has not elapsed',
      );

      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(provider.uploadCalls, 1, reason: 'coalesced into a single flush');
      final snapshot = await engine.store.load(testDriveScope.mountKey);
      expect(snapshot.pending, isEmpty);
    },
  );

  test(
    'notifyFilesVisible pulls immediately and every interval while visible',
    () async {
      final (controller, _, provider, _) = await makeController();
      addTearDown(controller.dispose);
      provider.records['/drive/report.md'] = bytesOf('from A');

      controller.notifyFilesVisible(true);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final pullsAfterOpen = provider.listCalls;
      expect(pullsAfterOpen, greaterThan(0), reason: 'Files open pulls once');

      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(
        provider.listCalls,
        greaterThan(pullsAfterOpen),
        reason: '60 s cadence (contracted to 30 ms in this test)',
      );

      final beforeHide = provider.listCalls;
      controller.notifyFilesVisible(false);
      // A cadence tick that queued while Files was visible can still land
      // its single-flight trailing pull just after the hide (the timer is
      // cancelled synchronously, but an in-flight drain may run one more
      // queued iteration). Give that one tick room to settle, then assert
      // the actual contract: the cadence is stopped and nothing pulls
      // anymore.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final settled = provider.listCalls;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(
        provider.listCalls,
        settled,
        reason: 'no pulls once Files is hidden',
      );
    },
  );

  test(
    'heartbeat and lease-only pulls never rebuild the session listing',
    () async {
      final (controller, _, provider, _) = await makeController();
      addTearDown(controller.dispose);
      provider.records[testDrivePath.absolute] = bytesOf('one');
      var events = 0;
      final sub = controller.contentPulled.listen((_) => events++);
      addTearDown(sub.cancel);

      await controller.pull();
      await Future<void>.delayed(Duration.zero);
      expect(events, 1);
      final version = controller.contentVersion;

      for (var i = 0; i < 6; i++) {
        provider.records['/drive/sessions/chat.jsonl.lease.json'] = bytesOf(
          'lease-$i',
        );
        provider.records['/drive/messages/chat_main/.heartbeat'] = bytesOf(
          'heartbeat-$i',
        );
        await controller.pull();
      }
      await Future<void>.delayed(Duration.zero);
      expect(events, 1, reason: 'ephemeral sidecars must not rebuild chats');
      expect(controller.contentVersion, version);

      provider.records[testDrivePath.absolute] = bytesOf(
        'real transcript edit',
      );
      await controller.pull();
      await Future<void>.delayed(Duration.zero);
      expect(events, 2, reason: 'a real content edit still notifies');
    },
  );

  test('notifyFocus pulls once when signed in', () async {
    final (controller, _, provider, _) = await makeController();
    addTearDown(controller.dispose);

    controller.notifyFocus();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(provider.listCalls, 1);
  });

  test(
    'unchanged periodic pulls do not reload Files or the open session',
    () async {
      final (controller, _, provider, store) = await makeController();
      addTearDown(controller.dispose);
      provider.records[testDrivePath.absolute] = bytesOf('one');
      var events = 0;
      final sub = controller.contentPulled.listen((_) => events++);
      addTearDown(sub.cancel);

      await controller.pull();
      await Future<void>.delayed(Duration.zero);
      expect(events, 1, reason: 'the first answer releases boot');
      final version = controller.contentVersion;
      await controller.pull();
      await Future<void>.delayed(Duration.zero);
      expect(events, 1, reason: 'same remote content is a no-op');
      expect(controller.contentVersion, version);
      expect(controller.lastPulledPaths, isEmpty);

      final current = await store.load(testDriveScope.mountKey);
      final timestampOnly = current.files[testDrivePath.absolute]!.copyWith(
        lastSyncedAt: DateTime.utc(2030),
      );
      await store.save(
        current.copyWith(
          files: {...current.files, testDrivePath.absolute: timestampOnly},
        ),
        expectedStorageRevision: current.storageRevision,
      );
      await controller.refresh();
      expect(
        controller.contentVersion,
        version,
        reason: 'sync timestamps are metadata, not content changes',
      );

      provider.records['/drive/new-from-other-device.md'] = bytesOf('two');
      await controller.pull();
      await Future<void>.delayed(Duration.zero);
      expect(events, 2, reason: 'a real remote addition still notifies');
      expect(controller.contentVersion, greaterThan(version));
      expect(
        controller.lastPulledPaths,
        contains('/drive/new-from-other-device.md'),
      );
    },
  );

  test('unchanged periodic pulls and reloads do not refresh quota', () async {
    var quotaReads = 0;
    final (controller, _, provider, _) = await makeController(
      quotaReader: () async {
        quotaReads++;
        return const DriveQuota(used: 10, limit: 100);
      },
    );
    addTearDown(controller.dispose);
    provider.records[testDrivePath.absolute] = bytesOf('one');

    await controller.refresh();
    expect(quotaReads, 1, reason: 'the initial successful load reads once');
    await controller.pull();
    expect(quotaReads, 2, reason: 'the initial remote addition is real');
    await controller.pull();
    await controller.refresh();
    expect(quotaReads, 2, reason: 'cursor/timestamp-only changes are no-ops');
    expect(controller.quota!.used, 10);
  });

  test('local upload/delete captures do not refresh quota', () async {
    var quotaReads = 0;
    final (controller, _, provider, _) = await makeController(
      quotaReader: () async {
        quotaReads++;
        return const DriveQuota(used: 10, limit: 100);
      },
    );
    addTearDown(controller.dispose);

    await controller.refresh();
    await controller.enqueueUpload(testDrivePath, bytesOf('queued'));
    await controller.enqueueDelete(testDrivePath);
    expect(quotaReads, 1);
    expect(provider.uploadCalls, 0);
    expect(provider.deleteCalls, 0);
  });

  test(
    'one real upload or delete refreshes quota once across flush+pull',
    () async {
      var used = 10;
      var quotaReads = 0;
      final (controller, _, provider, _) = await makeController(
        quotaReader: () async {
          quotaReads++;
          return DriveQuota(used: used, limit: 100);
        },
      );
      addTearDown(controller.dispose);

      await controller.refresh();
      await controller.enqueueUpload(testDrivePath, bytesOf('uploaded'));
      used = 20;
      await controller.synchronize();
      expect(provider.uploadCalls, 1);
      expect(quotaReads, 2);
      expect(controller.quota!.used, 20);

      await controller.enqueueDelete(testDrivePath);
      expect(quotaReads, 2, reason: 'the delete is still only local');
      used = 30;
      await controller.synchronize();
      expect(provider.deleteCalls, 1);
      expect(quotaReads, 3);
      expect(controller.quota!.used, 30);
    },
  );

  test('a real remote content change refreshes quota once', () async {
    var used = 10;
    var quotaReads = 0;
    final (controller, _, provider, _) = await makeController(
      quotaReader: () async {
        quotaReads++;
        return DriveQuota(used: used, limit: 100);
      },
    );
    addTearDown(controller.dispose);
    provider.records[testDrivePath.absolute] = bytesOf('one');

    await controller.pull();
    expect(quotaReads, 1);
    used = 20;
    provider.records[testDrivePath.absolute] = bytesOf('remote edit');
    await controller.pull();
    expect(quotaReads, 2);
    expect(controller.quota!.used, 20);
    await controller.pull();
    expect(quotaReads, 2);
  });

  test(
    'a transient sync error reload keeps quota without another read',
    () async {
      var quotaReads = 0;
      final (controller, _, provider, _) = await makeController(
        quotaReader: () async {
          quotaReads++;
          return const DriveQuota(used: 10, limit: 100);
        },
      );
      addTearDown(controller.dispose);
      provider.records[testDrivePath.absolute] = bytesOf('one');
      await controller.pull();
      expect(quotaReads, 1);

      provider.throwInList = StateError('temporary listing failure');
      await expectLater(controller.pull(), throwsA(isA<StateError>()));
      expect(controller.lastError, isA<StateError>());
      expect(quotaReads, 1);
      expect(controller.quota!.used, 10);
      provider.throwInList = null;
      await controller.refresh();
      expect(quotaReads, 1);
    },
  );

  test(
    'a quota read error keeps the last good value and does not retry a no-op',
    () async {
      var failQuota = false;
      var quotaReads = 0;
      final (controller, _, provider, _) = await makeController(
        quotaReader: () async {
          quotaReads++;
          if (failQuota) throw StateError('quota unavailable');
          return const DriveQuota(used: 10, limit: 100);
        },
      );
      addTearDown(controller.dispose);
      provider.records[testDrivePath.absolute] = bytesOf('one');
      await controller.pull();
      expect(controller.quota!.used, 10);

      failQuota = true;
      provider.records[testDrivePath.absolute] = bytesOf('remote edit');
      await controller.pull();
      expect(quotaReads, 2);
      expect(controller.quota!.used, 10);
      await controller.pull();
      expect(quotaReads, 2, reason: 'an unchanged retry is still a no-op');
    },
  );

  test(
    'quota-less controller keeps quota null through every operation',
    () async {
      final (controller, _, _, _) = await makeController();
      addTearDown(controller.dispose);
      await controller.refresh();
      await controller.pull();
      await controller.enqueueUpload(testDrivePath, bytesOf('queued'));
      await controller.flush();
      expect(controller.quota, isNull);
    },
  );

  test(
    'IT-AUTH-1: signed out — zero network, writes queue, sign-in flushes (AC8)',
    () async {
      final (controller, engine, provider, _) = await makeController(
        flushDebounce: const Duration(milliseconds: 10),
      );
      addTearDown(controller.dispose);

      controller.signOut();
      expect(controller.signedOut, isTrue);
      expect(controller.overallState.status, DriveSyncStatus.localOnly);
      expect(controller.overallState.providerDetails, 'signed out');

      // Writes still capture locally; flush/pull are silent no-ops.
      await controller.enqueueUpload(testDrivePath, bytesOf('offline edit'));
      await controller.flush();
      await controller.pull();
      await controller.notifyFocus();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(provider.uploadCalls, 0, reason: 'signed out: zero network');
      expect(provider.listCalls, 0, reason: 'signed out: zero network');
      final queued = await engine.store.load(testDriveScope.mountKey);
      expect(queued.pending, hasLength(1), reason: 'the write stays queued');

      // Sign back in (fence advances) → the queued write flushes.
      const reauthIdentity = CloudIdentity(
        tenantId: 'tenant-test',
        subject: 'subject-test',
        deviceId: 'device-test',
        authGeneration: 2,
      );
      controller.signIn(reauthIdentity);
      expect(controller.signedOut, isFalse);
      // signIn refences the queue and flushes internally; give it a beat.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(provider.uploadCalls, 1, reason: 'flush after sign-in');
      final flushed = await engine.store.load(testDriveScope.mountKey);
      expect(flushed.pending, isEmpty);
      final file = flushed.files[testDrivePath.absolute]!;
      expect(file.status, DriveSyncStatus.synced);
    },
  );

  test(
    'UT-STATE-1: overallState ranks per-file statuses severity-first',
    () async {
      final (controller, engine, provider, _) = await makeController();
      addTearDown(controller.dispose);
      // No snapshot yet → the loading arm.
      expect(controller.overallState.status, DriveSyncStatus.localOnly);
      expect(controller.overallState.providerDetails, 'loading');

      // A synced pull → synced + the latest lastSyncedAt.
      provider.records[testDrivePath.absolute] = bytesOf('state data');
      await controller.refresh();
      await controller.pull();
      await controller.refresh();
      expect(controller.overallState.status, DriveSyncStatus.synced);
      expect(controller.overallState.lastSyncedAt, isNotNull);

      // A queued write flips the aggregate dirty flag and carries the
      // head operation id.
      await controller.enqueueUpload(testDrivePath, bytesOf('dirty'));
      expect(controller.overallState.dirty, isTrue);
      final queued = await engine.store.load(testDriveScope.mountKey);
      expect(
        controller.overallState.operationId,
        queued.pending.first.operationId,
      );

      // Each severity-ranked status surfaces as the aggregate the moment
      // one file carries it (the drive badge's band selection).
      const ranks = [
        DriveSyncStatus.conflict,
        DriveSyncStatus.providerReauthRequired,
        DriveSyncStatus.planInactive,
        DriveSyncStatus.quotaExceeded,
        DriveSyncStatus.permanentError,
        DriveSyncStatus.syncing,
      ];
      for (final status in ranks) {
        final snapshot = await engine.store.load(testDriveScope.mountKey);
        final files = {...snapshot.files};
        files[testDrivePath.absolute] = files[testDrivePath.absolute]!.copyWith(
          status: status,
        );
        await engine.store.save(
          snapshot.copyWith(files: files),
          expectedStorageRevision: snapshot.storageRevision,
        );
        await controller.refresh();
        expect(
          controller.overallState.status,
          status,
          reason: '$status outranks the remaining per-file statuses',
        );
      }

      // No files at all → the no-drive-files arm.
      final snapshot = await engine.store.load(testDriveScope.mountKey);
      await engine.store.save(
        snapshot.copyWith(files: const {}),
        expectedStorageRevision: snapshot.storageRevision,
      );
      await controller.refresh();
      expect(controller.overallState.status, DriveSyncStatus.localOnly);
      expect(controller.overallState.providerDetails, 'no drive files');
    },
  );

  test(
    'UT-TIMER-1: a failing scheduled flush is recorded, never rethrown',
    () async {
      // gh-2618 review: the debounce Timer's future is unobserved — an
      // unknown store error (web IndexedDB quota) must not reject it into
      // an unhandled zone error; [lastError] carries it to the UI.
      final (controller, engine, provider, _) = await makeController();
      addTearDown(controller.dispose);
      provider.throwInUpload = StateError('idb quota exceeded');

      await controller.enqueueUpload(testDrivePath, bytesOf('one'));
      controller.scheduleFlush();
      await Future<void>.delayed(const Duration(milliseconds: 60));

      expect(controller.lastError, isA<StateError>());
      // A failed flush never drops bytes — the write stays queued.
      final queued = await engine.store.load(testDriveScope.mountKey);
      expect(queued.pending, hasLength(1));
    },
  );

  test('a transient flush failure retries without another write', () async {
    final (controller, engine, provider, _) = await makeController();
    addTearDown(controller.dispose);
    provider.failUploads = 1;

    await controller.enqueueUpload(testDrivePath, bytesOf('one'));
    controller.scheduleFlush();
    await Future<void>.delayed(const Duration(milliseconds: 90));

    expect(provider.uploadCalls, 2, reason: 'first attempt failed, retry won');
    final snapshot = await engine.store.load(testDriveScope.mountKey);
    expect(snapshot.pending, isEmpty);
    expect(
      snapshot.files[testDrivePath.absolute]!.status,
      DriveSyncStatus.synced,
    );
  });

  test(
    '37 transient FIFO operations drain to zero without starvation',
    () async {
      final (controller, engine, provider, _) = await makeController(
        flushDebounce: const Duration(milliseconds: 1),
        retryDelay: const Duration(milliseconds: 1),
        retryJitter: () => 0,
      );
      addTearDown(controller.dispose);
      provider.failUploads = 37;
      final paths = [
        for (var i = 0; i < 37; i++) DrivePath.parse('/drive/backlog/$i.txt'),
      ];
      for (var i = 0; i < paths.length; i++) {
        await controller.enqueueUpload(paths[i], bytesOf('payload-$i'));
      }
      expect(controller.pendingCount, 37);
      expect(controller.stateFor(paths.first).localRevision, '1');

      controller.scheduleFlush();
      var settled = await engine.store.load(testDriveScope.mountKey);
      for (var i = 0; i < 150 && settled.pending.isNotEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        settled = await engine.store.load(testDriveScope.mountKey);
      }
      expect(settled.pending, isEmpty);
      expect(
        provider.uploadCalls,
        74,
        reason: '37 transient failures + 37 commits',
      );
      expect(controller.pendingCount, 0);
      expect(controller.lastError, isNull);
    },
  );

  test(
    'UT-TIMER-2: a failing initial pull keeps the periodic cadence alive',
    () async {
      final (controller, engine, provider, _) = await makeController();
      addTearDown(controller.dispose);
      provider.throwInList = StateError('transient pull failure');

      // Old code awaited the pull BEFORE arming the timer: this await
      // rethrew and the cadence never started. New code arms first and
      // every scheduled pull is quiet.
      await controller.notifyFilesVisible(true);
      expect(controller.lastError, isA<StateError>());

      // The next periodic tick recovers and syncs.
      provider.throwInList = null;
      provider.records[testDrivePath.absolute] = bytesOf('from A');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final snapshot = await engine.store.load(testDriveScope.mountKey);
      final file = snapshot.files[testDrivePath.absolute];
      expect(
        file,
        isNotNull,
        reason: 'the periodic pull kept running past the transient failure',
      );
      expect(
        file!.status,
        anyOf(DriveSyncStatus.cloudOnly, DriveSyncStatus.synced),
        reason: 'lazy pull records the remote item once the cadence recovers',
      );
    },
  );

  group('directory sync aggregation', () {
    DriveFileState row(
      DriveSyncStatus status, {
      bool dirty = false,
      DateTime? syncedAt,
      String? details,
    }) => DriveFileState(
      collisionKey: 'collision',
      localRevision: 3,
      remoteRevision: 'remote-3',
      status: status,
      dirty: dirty,
      providerDetails: details,
      lastSyncedAt: syncedAt,
    );

    test('no tracked descendants and local-only rows stay local', () {
      expect(
        DriveSyncController.aggregateDriveDirectoryState(const []).status,
        DriveSyncStatus.localOnly,
      );
      expect(
        DriveSyncController.aggregateDriveDirectoryState([
          row(DriveSyncStatus.localOnly),
        ]).status,
        DriveSyncStatus.localOnly,
      );
    });

    test('synced folders are synced and expose the latest sync time', () {
      final older = DateTime.utc(2026, 1, 1);
      final newer = DateTime.utc(2026, 1, 2);
      final state = DriveSyncController.aggregateDriveDirectoryState([
        row(DriveSyncStatus.synced, syncedAt: older),
        row(DriveSyncStatus.synced, syncedAt: newer),
      ]);
      expect(state.status, DriveSyncStatus.synced);
      expect(state.lastSyncedAt, newer);
      expect(state.remoteRevision, 'remote-3');
    });

    test('the dominant conflict carries dirty and provider details', () {
      final state = DriveSyncController.aggregateDriveDirectoryState([
        row(DriveSyncStatus.synced),
        row(DriveSyncStatus.conflict, dirty: true, details: 'remote wins'),
      ]);
      expect(state.status, DriveSyncStatus.conflict);
      expect(state.dirty, isTrue);
      expect(state.providerDetails, 'remote wins');
    });
  });
}
