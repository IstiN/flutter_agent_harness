import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  const identity = CloudIdentity(
    tenantId: 'tenant-a',
    subject: 'subject-a',
    deviceId: 'device-a',
    authGeneration: 1,
  );
  final scope = DriveMountScope.forIdentity(
    providerId: 'fake-drive',
    connectionId: 'connection-a',
    identity: identity,
  );
  final path = DrivePath.parse('/drive/notes/a.txt');

  test(
    'offline edits persist self-contained operations and flush FIFO after restart',
    () async {
      final remote = FakeRemoteDriveProvider();
      final store = MemoryDriveSyncStore();
      var ids = 0;
      final env = MemoryExecutionEnv();
      final engine = DriveSyncEngine(
        provider: remote,
        store: store,
        env: env,
        operationId: () => 'op-device-a-${++ids}',
      );
      await engine.enqueueUpload(scope, identity, path, _bytes('one'));
      final second = DrivePath.parse('/drive/notes/b.txt');
      await engine.enqueueUpload(scope, identity, second, _bytes('two'));
      expect(remote.uploadCalls, 0);
      final beforeRestart = await store.load(scope.mountKey);
      expect(beforeRestart.pending, hasLength(2));
      expect(beforeRestart.pending.map((op) => utf8.decode(op.bytes)), [
        'one',
        'two',
      ]);

      final restarted = DriveSyncEngine(
        provider: remote,
        store: store,
        env: MemoryExecutionEnv(),
      );
      final synced = await restarted.flush(scope, identity);
      expect(synced.pending, isEmpty);
      expect(remote.uploadOrder, ['one', 'two']);
      expect(synced.files[path.absolute]!.status, DriveSyncStatus.synced);
      expect(synced.files[second.absolute]!.dirty, isFalse);
    },
  );

  test('UT-TOOLARGE-1: an upload the platform rejects as over-cap fences the '
      'entry tooLargeForDrive and never retries (owner major 4b)', () async {
    final remote = FakeRemoteDriveProvider();
    final store = MemoryDriveSyncStore();
    var ids = 0;
    final env = MemoryExecutionEnv();
    final engine = DriveSyncEngine(
      provider: remote,
      store: store,
      env: env,
      operationId: () => 'op-device-a-${++ids}',
    );
    await engine.enqueueUpload(scope, identity, path, _bytes('big'));

    remote.forcedError = const DriveProviderException(
      DriveErrorKind.tooLarge,
      'file too large for the account cap',
    );
    final fenced = await engine.flush(scope, identity);
    expect(
      fenced.files[path.absolute]!.status,
      DriveSyncStatus.tooLargeForDrive,
    );
    expect(fenced.files[path.absolute]!.dirty, isFalse);
    expect(fenced.pending, isEmpty); // the op is dropped — no retry
    final callsAfterFence = remote.uploadCalls;
    await engine.flush(scope, identity);
    expect(remote.uploadCalls, callsAfterFence); // a later flush stays quiet
  });

  test(
    'pull accepts a tombstone for a path never materialized locally',
    () async {
      final remote = FakeRemoteDriveProvider();
      final missing = DrivePath.parse('/drive/notes/never-here.txt');
      remote.history[scope.mountKey] = [
        RemoteDriveItem(
          path: missing,
          revision: 'r1',
          sha256: null,
          size: 0,
          modifiedAt: DateTime.utc(2026),
          deleted: true,
        ),
      ];
      final store = MemoryDriveSyncStore();
      final engine = DriveSyncEngine(
        provider: remote,
        store: store,
        env: MemoryExecutionEnv(),
      );
      final snapshot = await engine.pull(scope, identity);
      expect(snapshot.files[missing.absolute]!.status, DriveSyncStatus.synced);
      expect(snapshot.cursor, '1');
    },
  );

  test(
    'crash after remote success before CAS retries the same operation without duplication',
    () async {
      final remote = FakeRemoteDriveProvider();
      final inner = MemoryDriveSyncStore();
      final store = CrashAfterRemoteStore(inner);
      final engine = DriveSyncEngine(
        provider: remote,
        store: store,
        env: MemoryExecutionEnv(),
        operationId: () => 'op-crash-1',
      );
      await engine.enqueueUpload(scope, identity, path, _bytes('payload'));
      store.crashNextSave = true;
      await expectLater(engine.flush(scope, identity), throwsStateError);
      expect(remote.successfulUploads, 1);

      final restarted = DriveSyncEngine(
        provider: remote,
        store: inner,
        env: MemoryExecutionEnv(),
      );
      final synced = await restarted.flush(scope, identity);
      expect(remote.successfulUploads, 1);
      expect(remote.uploadCalls, 2);
      expect(synced.pending, isEmpty);
    },
  );

  test(
    'pending bytes are immutable even if the live local file changes before retry',
    () async {
      final remote = FakeRemoteDriveProvider();
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      final engine = DriveSyncEngine(
        provider: remote,
        store: store,
        env: env,
        operationId: () => 'op-bytes-1',
      );
      await engine.enqueueUpload(scope, identity, path, _bytes('durable'));
      (await env.writeFile(path.absolute, 'live-edit')).getOrThrow();
      await engine.flush(scope, identity);
      expect(remote.textAt(scope, path), 'durable');
    },
  );

  for (final mode in DriveSyncMode.values) {
    test(
      '${mode.name}: stale remote bytes never replace a pending local edit',
      () async {
        final remote = _FullListingRemoteDriveProvider()
          ..seed(scope, path, _bytes('base'));
        final store = MemoryDriveSyncStore();
        final env = MemoryExecutionEnv();
        final engine = DriveSyncEngine(
          provider: remote,
          store: store,
          env: env,
          mode: mode,
          operationId: () => 'op-pending-pull-1',
        );
        await engine.pull(scope, identity);
        if (mode == DriveSyncMode.lazy) {
          await engine.hydrate(scope, identity, path);
        }
        await engine.enqueueUpload(
          scope,
          identity,
          path,
          _bytes('local-newer'),
        );
        expect(
          utf8.decode((await env.readBinaryFile(path.absolute)).getOrThrow()),
          'local-newer',
        );

        final pulled = await engine.pull(scope, identity);

        expect(
          utf8.decode((await env.readBinaryFile(path.absolute)).getOrThrow()),
          'local-newer',
          reason:
              'the unchanged remote revision is the local edit\'s base, '
              'not newer content that may replace its pending bytes',
        );
        expect(pulled.pending, hasLength(1));
        expect(utf8.decode(pulled.pending.single.bytes), 'local-newer');
        expect(pulled.files[path.absolute]!.dirty, isTrue);
        expect(remote.textAt(scope, path), 'base');

        // A build affected by the old rollback could already have stale
        // sandbox bytes while the durable outbox still carries the full
        // local edit. The next pull must HEAL that copy, not leave it stale
        // forever after the remote upload catches up.
        (await env.writeFile(path.absolute, 'local')).getOrThrow();
        await engine.pull(scope, identity);
        expect(
          utf8.decode((await env.readBinaryFile(path.absolute)).getOrThrow()),
          'local-newer',
        );
      },
    );
  }

  for (final mode in DriveSyncMode.values) {
    test(
      '${mode.name}: a new pending file absent from the listing is healed',
      () async {
        final remote = _FullListingRemoteDriveProvider();
        final env = MemoryExecutionEnv();
        final engine = DriveSyncEngine(
          provider: remote,
          store: MemoryDriveSyncStore(),
          env: env,
          mode: mode,
          operationId: () => 'op-new-pending-pull-1',
        );
        await engine.enqueueUpload(scope, identity, path, _bytes('new-local'));
        (await env.writeFile(path.absolute, 'new')).getOrThrow();

        final pulled = await engine.pull(scope, identity);

        expect(
          utf8.decode((await env.readBinaryFile(path.absolute)).getOrThrow()),
          'new-local',
        );
        expect(pulled.pending, hasLength(1));
        expect(pulled.files[path.absolute]!.dirty, isTrue);
      },
    );
  }

  for (final mode in DriveSyncMode.values) {
    test(
      '${mode.name}: a same-base remote deletion conflicts with local work',
      () async {
        final remote = _FullListingRemoteDriveProvider()
          ..seed(scope, path, _bytes('base'));
        final env = MemoryExecutionEnv();
        final engine = DriveSyncEngine(
          provider: remote,
          store: MemoryDriveSyncStore(),
          env: env,
          mode: mode,
          operationId: () => 'op-delete-pending-pull-1',
        );
        await engine.pull(scope, identity);
        if (mode == DriveSyncMode.lazy) {
          await engine.hydrate(scope, identity, path);
        }
        await engine.enqueueUpload(
          scope,
          identity,
          path,
          _bytes('local-newer'),
        );
        // A full listing has no tombstone dialect: a vanished live row is
        // synthesized at the SAME revision the local edit is based on.
        remote.accounts[scope.mountKey]!.remove(path.absolute);

        final pulled = await engine.pull(scope, identity);

        expect(pulled.files[path.absolute]!.status, DriveSyncStatus.conflict);
        expect(pulled.pending, hasLength(1));
        expect(
          utf8.decode((await env.readBinaryFile(path.absolute)).getOrThrow()),
          'local-newer',
        );
      },
    );
  }

  test('pending repair never truncates a newer local append', () async {
    final remote = _FullListingRemoteDriveProvider()
      ..seed(scope, path, _bytes('base'));
    final env = MemoryExecutionEnv();
    final engine = DriveSyncEngine(
      provider: remote,
      store: MemoryDriveSyncStore(),
      env: env,
      operationId: () => 'op-repair-race-1',
    );
    await engine.enqueueUpload(scope, identity, path, _bytes('local-newer'));
    (await env.writeFile(path.absolute, 'local-newer-plus')).getOrThrow();

    await engine.pull(scope, identity);

    expect(
      utf8.decode((await env.readBinaryFile(path.absolute)).getOrThrow()),
      'local-newer-plus',
    );
  });

  for (final mode in DriveSyncMode.values) {
    test(
      '${mode.name}: flush heals stale sandbox bytes before upload',
      () async {
        final remote = _FullListingRemoteDriveProvider();
        final env = MemoryExecutionEnv();
        final engine = DriveSyncEngine(
          provider: remote,
          store: MemoryDriveSyncStore(),
          env: env,
          mode: mode,
          operationId: () => 'op-flush-repair-1',
        );
        await engine.enqueueUpload(
          scope,
          identity,
          path,
          _bytes('pending-full'),
        );
        (await env.writeFile(path.absolute, 'pending')).getOrThrow();

        // No preceding pull: production wiring starts flush first.
        final flushed = await engine.flush(scope, identity);

        expect(
          utf8.decode((await env.readBinaryFile(path.absolute)).getOrThrow()),
          'pending-full',
        );
        expect(remote.textAt(scope, path), 'pending-full');
        expect(flushed.pending, isEmpty);
      },
    );
  }

  test(
    'two devices never overwrite silently: conflict is durable and retry is parked',
    () async {
      final remote = FakeRemoteDriveProvider();
      remote.seed(scope, path, _bytes('base'));
      final engineA = _engine(remote, MemoryDriveSyncStore(), 'a');
      final engineB = _engine(remote, MemoryDriveSyncStore(), 'b');
      await engineA.pull(scope, identity);
      await engineB.pull(scope, identity);
      await engineA.enqueueUpload(scope, identity, path, _bytes('from-a'));
      await engineA.flush(scope, identity);
      await engineB.enqueueUpload(scope, identity, path, _bytes('from-b'));

      final conflict = await engineB.flush(scope, identity);
      expect(conflict.files[path.absolute]!.status, DriveSyncStatus.conflict);
      expect(conflict.pending, hasLength(1));
      expect(remote.textAt(scope, path), 'from-a');
      final calls = remote.uploadCalls;
      await engineB.flush(scope, identity);
      expect(
        remote.uploadCalls,
        calls,
        reason: 'a conflict must not auto-overwrite',
      );

      final resolved = await engineB.resolveConflictAcceptRemote(
        scope,
        identity,
        path,
      );
      expect(resolved.pending, isEmpty);
      expect(resolved.files[path.absolute]!.status, DriveSyncStatus.synced);
      expect(
        utf8.decode(
          (await engineB.env.readBinaryFile(path.absolute)).getOrThrow(),
        ),
        'from-a',
      );
    },
  );

  test('explicit keep-local rebases on the fetched remote revision', () async {
    final remote = FakeRemoteDriveProvider();
    remote.seed(scope, path, _bytes('base'));
    final engineA = _engine(remote, MemoryDriveSyncStore(), 'a');
    final engineB = _engine(remote, MemoryDriveSyncStore(), 'b');
    await engineA.pull(scope, identity);
    await engineB.pull(scope, identity);
    await engineA.enqueueUpload(scope, identity, path, _bytes('from-a'));
    await engineA.flush(scope, identity);
    await engineB.enqueueUpload(scope, identity, path, _bytes('from-b'));
    await engineB.flush(scope, identity);
    await engineB.resolveConflictKeepLocal(scope, identity, path);
    final synced = await engineB.flush(scope, identity);
    expect(synced.files[path.absolute]!.status, DriveSyncStatus.synced);
    expect(remote.textAt(scope, path), 'from-b');
    expect(remote.itemAt(scope, path).revision, 'r3');
  });

  test(
    'same operation id with a different fingerprint is rejected without mutation',
    () async {
      final remote = FakeRemoteDriveProvider();
      final first = DriveUploadRequest(
        scope: scope,
        path: path,
        bytes: _bytes('one'),
        operationId: 'op-same-01',
      );
      final second = DriveUploadRequest(
        scope: scope,
        path: path,
        bytes: _bytes('two'),
        operationId: 'op-same-01',
      );
      expect((await remote.upload(first)).isOk, isTrue);
      final replay = await remote.upload(second);
      expect(replay.error!.kind, DriveErrorKind.operationFingerprintMismatch);
      expect(remote.textAt(scope, path), 'one');
      expect(remote.successfulUploads, 1);
    },
  );

  test('quota failures are per-account, durable and recoverable', () async {
    final remote = FakeRemoteDriveProvider()
      ..remainingQuota[scope.mountKey] = 3;
    final store = MemoryDriveSyncStore();
    final engine = DriveSyncEngine(
      provider: remote,
      store: store,
      env: MemoryExecutionEnv(),
      operationId: () => 'op-quota-1',
    );
    await engine.enqueueUpload(scope, identity, path, _bytes('four'));
    final failed = await engine.flush(scope, identity);
    expect(failed.files[path.absolute]!.status, DriveSyncStatus.quotaExceeded);
    expect(failed.pending, hasLength(1));

    const otherIdentity = CloudIdentity(
      tenantId: 'tenant-a',
      subject: 'subject-b',
      deviceId: 'device-b',
      authGeneration: 1,
    );
    final otherScope = DriveMountScope.forIdentity(
      providerId: 'fake-drive',
      connectionId: 'connection-a',
      identity: otherIdentity,
    );
    final other = DriveSyncEngine(
      provider: remote,
      store: MemoryDriveSyncStore(),
      env: MemoryExecutionEnv(),
      operationId: () => 'op-other-1',
    );
    await other.enqueueUpload(otherScope, otherIdentity, path, _bytes('four'));
    await other.flush(otherScope, otherIdentity);
    expect(remote.textAt(otherScope, path), 'four');

    remote.remainingQuota[scope.mountKey] = 100;
    final recovered = await engine.flush(scope, identity);
    expect(recovered.pending, isEmpty);
    expect(recovered.files[path.absolute]!.status, DriveSyncStatus.synced);
  });

  test(
    'inactive plan and provider reauth are not reported as local success',
    () async {
      final remote = FakeRemoteDriveProvider()
        ..forcedError = const DriveProviderException(
          DriveErrorKind.inactivePlan,
          'upgrade required',
          providerOperationId: 'provider-op-9',
        );
      final engine = DriveSyncEngine(
        provider: remote,
        store: MemoryDriveSyncStore(),
        env: MemoryExecutionEnv(),
        operationId: () => 'op-plan-01',
      );
      await engine.enqueueUpload(scope, identity, path, _bytes('body'));
      final failed = await engine.flush(scope, identity);
      expect(failed.files[path.absolute]!.status, DriveSyncStatus.planInactive);
      expect(failed.files[path.absolute]!.providerDetails, 'upgrade required');
      expect(failed.pending, hasLength(1));
    },
  );

  test(
    'auth generation advance fences pending work before provider traffic',
    () async {
      final remote = FakeRemoteDriveProvider();
      final engine = DriveSyncEngine(
        provider: remote,
        store: MemoryDriveSyncStore(),
        env: MemoryExecutionEnv(),
        operationId: () => 'op-fence-1',
      );
      await engine.enqueueUpload(scope, identity, path, _bytes('body'));
      await expectLater(
        engine.flush(scope, identity.nextGeneration()),
        throwsA(isA<DriveProviderException>()),
      );
      expect(remote.uploadCalls, 0);
    },
  );

  test('parallel local writes serialize store revisions', () async {
    final remote = FakeRemoteDriveProvider();
    final store = MemoryDriveSyncStore();
    final engine = DriveSyncEngine(
      provider: remote,
      store: store,
      env: MemoryExecutionEnv(),
    );
    final pathA = DrivePath.parse('/drive/notes/a.txt');
    final pathB = DrivePath.parse('/drive/notes/b.txt');

    await Future.wait([
      engine.enqueueUpload(scope, identity, pathA, _bytes('a')),
      engine.enqueueUpload(scope, identity, pathB, _bytes('b')),
    ]);

    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending, hasLength(2));
    expect(
      snapshot.files[pathA.absolute]!.localRevision,
      isNot(snapshot.files[pathB.absolute]!.localRevision),
    );
  });

  test(
    'parallel hydration errors merge into the latest store revision',
    () async {
      final remote = DownloadFailProvider();
      final store = MemoryDriveSyncStore();
      final engine = DriveSyncEngine(
        provider: remote,
        store: store,
        env: MemoryExecutionEnv(),
        mode: DriveSyncMode.lazy,
      );
      final missingA = DrivePath.parse('/drive/missing/a.txt');
      final missingB = DrivePath.parse('/drive/missing/b.txt');
      remote.seed(scope, missingA, _bytes('a'));
      remote.seed(scope, missingB, _bytes('b'));
      await engine.pull(scope, identity);

      await Future.wait([
        expectLater(
          engine.hydrate(scope, identity, missingA),
          throwsA(isA<DriveProviderException>()),
        ),
        expectLater(
          engine.hydrate(scope, identity, missingB),
          throwsA(isA<DriveProviderException>()),
        ),
      ]);

      final snapshot = await store.load(scope.mountKey);
      expect(snapshot.files[missingA.absolute]!.providerDetails, 'not found');
      expect(snapshot.files[missingB.absolute]!.providerDetails, 'not found');
    },
  );

  test(
    'CAS prevents two tabs from silently losing each other pending edits',
    () async {
      final store = MemoryDriveSyncStore();
      final first = await store.load(scope.mountKey);
      final second = await store.load(scope.mountKey);
      await store.save(first, expectedStorageRevision: 0);
      await expectLater(
        store.save(second, expectedStorageRevision: 0),
        throwsA(isA<DriveStoreConcurrencyException>()),
      );
    },
  );

  // gh-2631 R5.2 (carried fix): an append storm must not enqueue N
  // full-content operations — a second pending upload for the SAME path
  // replaces the last one (same idempotency key, latest bytes).
  test('UT-COALESCE-1: an append storm on one path leaves ONE pending op '
      'carrying the latest bytes under the stable idempotency key', () async {
    final remote = FakeRemoteDriveProvider();
    final store = MemoryDriveSyncStore();
    final engine = _engine(remote, store, 'coalesce');
    for (final chunk in ['part 1', 'part 2', 'part 3']) {
      await engine.enqueueUpload(scope, identity, path, _bytes(chunk));
    }
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending, hasLength(1));
    expect(utf8.decode(snapshot.pending.single.bytes), 'part 3');
    // The idempotency key stays the FIRST enqueued one (it never went
    // remote, so reuse is safe and keeps the operation fingerprintable).
    expect(snapshot.pending.single.operationId, 'op-device-coalesce-1');
    expect(snapshot.pending.single.sha256, cryptoSha256(_bytes('part 3')));
    expect(snapshot.files[path.absolute]!.localRevision, 3);
    expect(snapshot.nextLocalRevision, 4);

    final synced = await engine.flush(scope, identity);
    expect(synced.pending, isEmpty);
    expect(remote.successfulUploads, 1);
    expect(remote.textAt(scope, path), 'part 3');
    expect(synced.files[path.absolute]!.status, DriveSyncStatus.synced);
    expect(synced.files[path.absolute]!.dirty, isFalse);
  });

  test('UT-COALESCE-2: a mixed-path storm coalesces per path only', () async {
    final remote = FakeRemoteDriveProvider();
    final store = MemoryDriveSyncStore();
    final engine = _engine(remote, store, 'mixed');
    final other = DrivePath.parse('/drive/notes/b.txt');
    await engine.enqueueUpload(scope, identity, path, _bytes('a1'));
    await engine.enqueueUpload(scope, identity, other, _bytes('b1'));
    await engine.enqueueUpload(scope, identity, path, _bytes('a2'));
    await engine.enqueueUpload(scope, identity, other, _bytes('b2'));
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending, hasLength(2));
    expect(snapshot.pending.map((op) => utf8.decode(op.bytes)).toList(), [
      'a2',
      'b2',
    ]);

    final synced = await engine.flush(scope, identity);
    expect(synced.pending, isEmpty);
    expect(remote.successfulUploads, 2);
    expect(remote.textAt(scope, path), 'a2');
    expect(remote.textAt(scope, other), 'b2');
  });

  test('UT-COALESCE-3: a pending delete is never swallowed by a later '
      'upload coalesce', () async {
    final remote = FakeRemoteDriveProvider();
    remote.seed(scope, path, _bytes('base'));
    final store = MemoryDriveSyncStore();
    final engine = _engine(remote, store, 'delete-mix');
    await engine.pull(scope, identity);
    await engine.enqueueDelete(scope, identity, path);
    await engine.enqueueUpload(scope, identity, path, _bytes('reborn'));
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending, hasLength(2));
    expect(snapshot.pending.first.delete, isTrue);
    expect(utf8.decode(snapshot.pending.last.bytes), 'reborn');

    final synced = await engine.flush(scope, identity);
    expect(synced.pending, isEmpty);
    // Both operations replayed in order: the remote record ends as the
    // re-created upload (the delete was consumed, not swallowed).
    expect(remote.textAt(scope, path), 'reborn');
    expect(remote.itemAt(scope, path).deleted, isFalse);
  });

  test('UT-COALESCE-4: an upload before a pending delete is never '
      'coalesced across the delete (upload→delete→upload)', () async {
    final remote = FakeRemoteDriveProvider();
    remote.seed(scope, path, _bytes('base'));
    final store = MemoryDriveSyncStore();
    final engine = _engine(remote, store, 'udr');
    await engine.pull(scope, identity);
    // The reported sequence: write v1, delete, re-create v2. Coalescing
    // v2 into v1 (which sits BEFORE the delete) would reorder the queue
    // to [upload(v2), delete] and the flush would tombstone the remote
    // record while the local copy looks fine — the file silently
    // vanishes from every other device.
    await engine.enqueueUpload(scope, identity, path, _bytes('v1'));
    await engine.enqueueDelete(scope, identity, path);
    await engine.enqueueUpload(scope, identity, path, _bytes('v2'));
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.pending, hasLength(3));
    expect(utf8.decode(snapshot.pending[0].bytes), 'v1');
    expect(snapshot.pending[1].delete, isTrue);
    expect(utf8.decode(snapshot.pending[2].bytes), 'v2');

    final synced = await engine.flush(scope, identity);
    expect(synced.pending, isEmpty);
    // Replay order preserved: the re-created upload lands AFTER the
    // delete, so the drive record is v2 — never a tombstone.
    expect(remote.textAt(scope, path), 'v2');
    expect(remote.itemAt(scope, path).deleted, isFalse);
  });

  test('delete is conditional and produces a remote tombstone', () async {
    final remote = FakeRemoteDriveProvider();
    remote.seed(scope, path, _bytes('base'));
    final engine = _engine(remote, MemoryDriveSyncStore(), 'delete');
    await engine.pull(scope, identity);
    await engine.enqueueDelete(scope, identity, path);
    final synced = await engine.flush(scope, identity);
    expect(synced.pending, isEmpty);
    expect(remote.itemAt(scope, path).deleted, isTrue);
    expect((await engine.env.exists(path.absolute)).getOrThrow(), isFalse);
  });

  test('reusable external-provider contract passes a complete fake', () async {
    final remote = FakeRemoteDriveProvider();
    final checks = await runRemoteDriveProviderContract(
      provider: remote,
      scope: scope,
      allowMutations: true,
    );
    expect(checks, hasLength(7));
    expect(
      checks.where((check) => !check.passed),
      isEmpty,
      reason: checks
          .map((check) => '${check.name}: ${check.details}')
          .join('\n'),
    );
    await expectLater(
      runRemoteDriveProviderContract(
        provider: remote,
        scope: scope,
        allowMutations: false,
      ),
      throwsStateError,
    );
  });
}

DriveSyncEngine _engine(
  FakeRemoteDriveProvider remote,
  DriveSyncStore store,
  String prefix,
) {
  var ids = 0;
  return DriveSyncEngine(
    provider: remote,
    store: store,
    env: MemoryExecutionEnv(),
    operationId: () => 'op-device-$prefix-${++ids}',
  );
}

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

final class CrashAfterRemoteStore implements DriveSyncStore {
  CrashAfterRemoteStore(this.inner);
  final MemoryDriveSyncStore inner;
  bool crashNextSave = false;

  @override
  Future<DriveWorkspaceSnapshot> load(String scopeKey) => inner.load(scopeKey);

  @override
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) {
    if (crashNextSave) {
      crashNextSave = false;
      throw StateError('simulated browser crash after remote mutation');
    }
    return inner.save(
      snapshot,
      expectedStorageRevision: expectedStorageRevision,
    );
  }
}

final class _RemoteRecord {
  const _RemoteRecord(this.item, this.bytes);
  final RemoteDriveItem item;
  final Uint8List bytes;
}

/// The no-`changes` provider dialect used by the JSR drive extension: every
/// poll is a COMPLETE live listing, so unchanged remote rows are re-evaluated.
final class _FullListingRemoteDriveProvider extends FakeRemoteDriveProvider {
  @override
  Future<DriveResult<DriveChangesPage>> changes(
    DriveChangesRequest request,
  ) async {
    final files = accounts[request.scope.mountKey] ?? {};
    return DriveResult.ok(
      DriveChangesPage(
        items: files.values.map((record) => record.item).toList(),
        nextCursor: 'full',
        fullListing: true,
      ),
    );
  }
}

final class _OperationRecord {
  const _OperationRecord(this.fingerprint, this.item);
  final String fingerprint;
  final RemoteDriveItem item;
}

final class DownloadFailProvider extends FakeRemoteDriveProvider {
  @override
  Future<DriveResult<RemoteDriveDownload>> download(
    DriveMountScope scope,
    DrivePath path,
  ) async => const DriveResult.failure(
    DriveProviderException(DriveErrorKind.notFound, 'not found'),
  );
}

final class FakeRemoteDriveProvider implements DriveSyncProvider {
  @override
  String get providerId => 'fake-drive';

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

  final accounts = <String, Map<String, _RemoteRecord>>{};
  final history = <String, List<RemoteDriveItem>>{};
  final revisions = <String, int>{};
  final remainingQuota = <String, int>{};
  final dedup = <String, _OperationRecord>{};
  final uploadOrder = <String>[];
  int uploadCalls = 0;
  int successfulUploads = 0;
  DriveProviderException? forcedError;

  Map<String, _RemoteRecord> _files(DriveMountScope scope) =>
      accounts.putIfAbsent(scope.mountKey, () => {});
  List<RemoteDriveItem> _history(DriveMountScope scope) =>
      history.putIfAbsent(scope.mountKey, () => []);

  void seed(DriveMountScope scope, DrivePath path, Uint8List bytes) {
    final revision = 'r${(revisions[scope.mountKey] ?? 0) + 1}';
    revisions[scope.mountKey] = int.parse(revision.substring(1));
    final item = RemoteDriveItem(
      path: path,
      revision: revision,
      sha256: cryptoSha256(bytes),
      size: bytes.length,
      modifiedAt: DateTime.utc(2026),
    );
    _files(scope)[path.absolute] = _RemoteRecord(item, bytes);
    _history(scope).add(item);
  }

  RemoteDriveItem itemAt(DriveMountScope scope, DrivePath path) =>
      _files(scope)[path.absolute]!.item;
  String textAt(DriveMountScope scope, DrivePath path) =>
      utf8.decode(_files(scope)[path.absolute]!.bytes);

  @override
  Future<DriveResult<RemoteDriveItem>> upload(
    DriveUploadRequest request,
  ) async {
    uploadCalls++;
    final key = '${request.scope.mountKey}:${request.operationId}';
    final fingerprint = driveOperationFingerprint(request);
    final previous = dedup[key];
    if (previous != null) {
      return previous.fingerprint == fingerprint
          ? DriveResult.ok(previous.item)
          : const DriveResult.failure(
              DriveProviderException(
                DriveErrorKind.operationFingerprintMismatch,
                'operation id was reused with different payload/base',
              ),
            );
    }
    if (forcedError != null) return DriveResult.failure(forcedError);
    final current = _files(request.scope)[request.path.absolute];
    if (current?.item.revision != request.baseRevision) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.preconditionFailed,
          'base mismatch',
        ),
      );
    }
    final quota = remainingQuota[request.scope.mountKey];
    if (quota != null && request.bytes.length > quota) {
      return const DriveResult.failure(
        DriveProviderException(DriveErrorKind.quotaExceeded, 'account quota'),
      );
    }
    if (quota != null) {
      remainingQuota[request.scope.mountKey] = quota - request.bytes.length;
    }
    seed(request.scope, request.path, request.bytes);
    final item = itemAt(request.scope, request.path);
    dedup[key] = _OperationRecord(fingerprint, item);
    uploadOrder.add(utf8.decode(request.bytes));
    successfulUploads++;
    return DriveResult.ok(item);
  }

  @override
  Future<DriveResult<RemoteDriveItem>> delete(
    DriveDeleteRequest request,
  ) async {
    final current = _files(request.scope)[request.path.absolute];
    if (current?.item.revision != request.baseRevision) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.preconditionFailed,
          'base mismatch',
        ),
      );
    }
    final revision = 'r${(revisions[request.scope.mountKey] ?? 0) + 1}';
    revisions[request.scope.mountKey] = int.parse(revision.substring(1));
    final item = RemoteDriveItem(
      path: request.path,
      revision: revision,
      sha256: null,
      size: 0,
      modifiedAt: DateTime.utc(2026),
      deleted: true,
    );
    _files(request.scope)[request.path.absolute] = _RemoteRecord(
      item,
      Uint8List(0),
    );
    _history(request.scope).add(item);
    return DriveResult.ok(item);
  }

  @override
  Future<DriveResult<RemoteDriveItem>> get(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    final record = _files(scope)[path.absolute];
    return record == null
        ? const DriveResult.failure(
            DriveProviderException(DriveErrorKind.notFound, 'not found'),
          )
        : DriveResult.ok(record.item);
  }

  @override
  Future<DriveResult<RemoteDriveDownload>> download(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    final record = _files(scope)[path.absolute];
    return record == null
        ? const DriveResult.failure(
            DriveProviderException(DriveErrorKind.notFound, 'not found'),
          )
        : DriveResult.ok(
            RemoteDriveDownload(item: record.item, bytes: record.bytes),
          );
  }

  @override
  Future<DriveResult<List<RemoteDriveItem>>> list(
    DriveListRequest request,
  ) async {
    final prefix = request.path.absolute;
    return DriveResult.ok(
      _files(request.scope).values
          .where((record) => record.item.path.absolute.startsWith(prefix))
          .map((record) => record.item)
          .toList(),
    );
  }

  @override
  Future<DriveResult<DriveChangesPage>> changes(
    DriveChangesRequest request,
  ) async {
    final all = _history(request.scope);
    final offset = request.cursor == null ? 0 : int.parse(request.cursor!);
    final items = all.skip(offset).toList();
    return DriveResult.ok(
      DriveChangesPage(items: items, nextCursor: '${all.length}'),
    );
  }
}
