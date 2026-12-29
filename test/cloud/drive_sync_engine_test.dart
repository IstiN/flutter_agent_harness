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

  test(
    'upload capture can skip duplicate local IO without changing outbox',
    () async {
      final fixedNow = DateTime.utc(2026, 1, 2);

      Future<({DriveWorkspaceSnapshot snapshot, _CountingExecutionEnv env})>
      capture(bool writeLocal) async {
        final delegate = MemoryExecutionEnv();
        // HydratingEnv's delegate write has already succeeded before capture.
        await delegate.writeFile(path.absolute, 'payload');
        final env = _CountingExecutionEnv(delegate);
        final engine = DriveSyncEngine(
          provider: FakeRemoteDriveProvider(),
          store: MemoryDriveSyncStore(),
          env: env,
          now: () => fixedNow,
          operationId: () => 'op-capture-upload',
        );
        final snapshot = await engine.enqueueUpload(
          scope,
          identity,
          path,
          _bytes('payload'),
          writeLocal: writeLocal,
        );
        return (snapshot: snapshot, env: env);
      }

      final defaultCapture = await capture(true);
      final optedOut = await capture(false);

      expect(defaultCapture.env.createDirCalls, 1);
      expect(defaultCapture.env.writeCalls, 1);
      expect(optedOut.env.createDirCalls, 0);
      expect(optedOut.env.writeCalls, 0);
      expect(
        jsonEncode(optedOut.snapshot.payloadJson()),
        jsonEncode(defaultCapture.snapshot.payloadJson()),
      );
      expect(
        optedOut.snapshot.pending.single.sha256,
        cryptoSha256(_bytes('payload')),
      );
    },
  );

  test(
    'delete capture can skip duplicate local IO without changing outbox',
    () async {
      final fixedNow = DateTime.utc(2026, 1, 2);

      Future<({DriveWorkspaceSnapshot snapshot, _CountingExecutionEnv env})>
      capture(bool removeLocal) async {
        final delegate = MemoryExecutionEnv();
        await delegate.writeFile(path.absolute, 'payload');
        final env = _CountingExecutionEnv(delegate);
        final engine = DriveSyncEngine(
          provider: FakeRemoteDriveProvider(),
          store: MemoryDriveSyncStore(),
          env: env,
          now: () => fixedNow,
          operationId: () => 'op-capture-delete',
        );
        final snapshot = await engine.enqueueDelete(
          scope,
          identity,
          path,
          removeLocal: removeLocal,
        );
        return (snapshot: snapshot, env: env);
      }

      final defaultCapture = await capture(true);
      final optedOut = await capture(false);

      expect(defaultCapture.env.removeCalls, 1);
      expect(optedOut.env.removeCalls, 0);
      expect(
        jsonEncode(optedOut.snapshot.payloadJson()),
        jsonEncode(defaultCapture.snapshot.payloadJson()),
      );
      expect(
        optedOut.snapshot.pending.single.sha256,
        cryptoSha256(Uint8List(0)),
      );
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

  test(
    'auto: equal SHA and already-absent delete create no revision',
    () async {
      final remote = FakeRemoteDriveProvider()
        ..seed(scope, path, _bytes('same'));
      final engine = _autoEngine(remote, MemoryDriveSyncStore(), 'fast');
      await engine.pull(scope, identity);
      await engine.enqueueUpload(scope, identity, path, _bytes('same'));
      final revisions = remote.revisions[scope.mountKey];
      final synced = await engine.flush(scope, identity);
      expect(synced.pending, isEmpty);
      expect(remote.revisions[scope.mountKey], revisions);

      await engine.enqueueDelete(scope, identity, path);
      remote.accounts[scope.mountKey]!.remove(path.absolute);
      final deleted = await engine.flush(scope, identity);
      expect(deleted.pending, isEmpty);
      expect(remote.revisions[scope.mountKey], revisions);
    },
  );

  test(
    'auto: edit/delete keeps content and local edit survives remote delete',
    () async {
      final remote = FakeRemoteDriveProvider()
        ..seed(scope, path, _bytes('base'));
      final a = _autoEngine(remote, MemoryDriveSyncStore(), 'edit-a');
      final b = _autoEngine(remote, MemoryDriveSyncStore(), 'edit-b');
      await a.pull(scope, identity);
      await b.pull(scope, identity);
      await a.enqueueUpload(scope, identity, path, _bytes('remote-edit'));
      await a.flush(scope, identity);
      await b.enqueueDelete(scope, identity, path);
      final kept = await b.flush(scope, identity);
      expect(kept.pending, isEmpty);
      expect(remote.textAt(scope, path), 'remote-edit');
      expect(
        utf8.decode((await b.env.readBinaryFile(path.absolute)).getOrThrow()),
        'remote-edit',
      );

      final c = _autoEngine(remote, MemoryDriveSyncStore(), 'edit-c');
      await c.pull(scope, identity);
      await c.enqueueUpload(scope, identity, path, _bytes('local-kept'));
      remote.accounts[scope.mountKey]!.remove(path.absolute);
      final recreated = await c.flush(scope, identity);
      expect(recreated.pending, isEmpty);
      expect(remote.textAt(scope, path), 'local-kept');
    },
  );

  test(
    'auto: two-device session appends converge without duplicate ids',
    () async {
      final sessionPath = DrivePath.parse(
        '/drive/sessions/----/2026-01-01_00_s1.jsonl',
      );
      final base = _session('s1', [(id: 'root', parent: null, text: 'base')]);
      final remote = FakeRemoteDriveProvider()..seed(scope, sessionPath, base);
      final a = _autoEngine(remote, MemoryDriveSyncStore(), 'jsonl-a');
      final b = _autoEngine(remote, MemoryDriveSyncStore(), 'jsonl-b');
      await a.pull(scope, identity);
      await b.pull(scope, identity);
      await a.enqueueUpload(
        scope,
        identity,
        sessionPath,
        _session('s1', [
          (id: 'root', parent: null, text: 'base'),
          (id: 'a', parent: 'root', text: 'from-a'),
        ]),
      );
      await a.flush(scope, identity);
      await b.enqueueUpload(
        scope,
        identity,
        sessionPath,
        _session('s1', [
          (id: 'root', parent: null, text: 'base'),
          (id: 'b', parent: 'root', text: 'from-b'),
        ]),
      );
      final merged = await b.flush(scope, identity);
      expect(merged.pending, isEmpty);
      final text = remote.textAt(scope, sessionPath);
      expect(text, contains('from-a'));
      expect(text, contains('from-b'));
      expect(RegExp('"id":"root"').allMatches(text), hasLength(1));
      expect(text.indexOf('"id":"root"'), lessThan(text.indexOf('"id":"a"')));

      await a.pull(scope, identity);
      expect(
        utf8.decode(
          (await a.env.readBinaryFile(sessionPath.absolute)).getOrThrow(),
        ),
        text,
      );
    },
  );

  test('auto: divergent same-id session payloads are backed up', () async {
    final sessionPath = DrivePath.parse(
      '/drive/sessions/----/2026-01-01_00_s2.jsonl',
    );
    final remote = FakeRemoteDriveProvider()
      ..seed(
        scope,
        sessionPath,
        _session('s2', [(id: 'root', parent: null, text: 'base')]),
      );
    final a = _autoEngine(remote, MemoryDriveSyncStore(), 'dup-a');
    final b = _autoEngine(remote, MemoryDriveSyncStore(), 'dup-b');
    await a.pull(scope, identity);
    await b.pull(scope, identity);
    await a.enqueueUpload(
      scope,
      identity,
      sessionPath,
      _session('s2', [(id: 'root', parent: null, text: 'payload-a')]),
    );
    await a.flush(scope, identity);
    await b.enqueueUpload(
      scope,
      identity,
      sessionPath,
      _session('s2', [(id: 'root', parent: null, text: 'payload-b')]),
    );
    final resolved = await b.flush(scope, identity);
    expect(resolved.pending, isEmpty);
    final active = remote.textAt(scope, sessionPath);
    expect(RegExp('"id":"root"').allMatches(active), hasLength(1));
    final backups = remote.accounts[scope.mountKey]!.entries
        .where((entry) => entry.key.contains('/.fah/conflict-backups/'))
        .toList();
    expect(backups, hasLength(1));
    final backupText = utf8.decode(backups.single.value.bytes);
    expect(
      backupText,
      contains(active.contains('payload-a') ? 'payload-b' : 'payload-a'),
    );
    expect(
      (await b.env.readBinaryFile(backups.single.key)).getOrThrow(),
      backups.single.value.bytes,
    );
  });

  test(
    'auto: binary winner is deterministic and loser is durable locally and remotely',
    () async {
      final remote = FakeRemoteDriveProvider()
        ..seed(scope, path, _bytes('base'));
      final a = _autoEngine(remote, MemoryDriveSyncStore(), 'bin-a');
      final b = _autoEngine(remote, MemoryDriveSyncStore(), 'bin-b');
      await a.pull(scope, identity);
      await b.pull(scope, identity);
      await a.enqueueUpload(scope, identity, path, _bytes('from-a'));
      await a.flush(scope, identity);
      await b.enqueueUpload(scope, identity, path, _bytes('from-b'));
      final resolved = await b.flush(scope, identity);
      expect(resolved.pending, isEmpty);
      final localSha = cryptoSha256(_bytes('from-b'));
      final remoteSha = cryptoSha256(_bytes('from-a'));
      final winner = localSha.compareTo(remoteSha) < 0 ? 'from-b' : 'from-a';
      final loser = winner == 'from-b' ? 'from-a' : 'from-b';
      expect(remote.textAt(scope, path), winner);
      final backups = remote.accounts[scope.mountKey]!.entries
          .where((entry) => entry.key.contains('/.fah/conflict-backups/'))
          .toList();
      expect(backups, hasLength(1));
      expect(utf8.decode(backups.single.value.bytes), loser);
      expect(
        utf8.decode(
          (await b.env.readBinaryFile(backups.single.key)).getOrThrow(),
        ),
        loser,
      );
    },
  );

  test(
    'auto: backup failure leaves pending bytes and retries non-modally',
    () async {
      final remote = FakeRemoteDriveProvider()
        ..seed(scope, path, _bytes('base'));
      final a = _autoEngine(remote, MemoryDriveSyncStore(), 'retry-a');
      final b = _autoEngine(remote, MemoryDriveSyncStore(), 'retry-b');
      await a.pull(scope, identity);
      await b.pull(scope, identity);
      await a.enqueueUpload(scope, identity, path, _bytes('from-a'));
      await a.flush(scope, identity);
      await b.enqueueUpload(scope, identity, path, _bytes('from-b'));
      remote.failConflictBackups = true;
      final pending = await b.flush(scope, identity);
      expect(pending.pending.single.bytes, _bytes('from-b'));
      expect(pending.files[path.absolute]!.status, DriveSyncStatus.syncing);
      expect(remote.textAt(scope, path), 'from-a');
      expect(
        utf8.decode((await b.env.readBinaryFile(path.absolute)).getOrThrow()),
        'from-b',
      );

      remote.failConflictBackups = false;
      final recovered = await b.flush(scope, identity);
      expect(recovered.pending, isEmpty);
      expect(
        recovered.files[path.absolute]!.autoResolution,
        contains('backed up'),
      );
    },
  );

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
  test('append-only session upload sends only the new suffix', () async {
    final remote = FakeRemoteDriveProvider();
    final store = MemoryDriveSyncStore();
    var ids = 0;
    final engine = DriveSyncEngine(
      provider: remote,
      store: store,
      env: MemoryExecutionEnv(),
      operationId: () => 'op-append-${++ids}',
    );
    final session = DrivePath.parse('/drive/sessions/s.jsonl');
    await engine.enqueueUpload(scope, identity, session, _bytes('{"a":1}\n'));
    var snapshot = await engine.flush(scope, identity);
    expect(remote.uploadCalls, 1);
    expect(remote.appendCalls, 0);
    snapshot = await engine.enqueueUpload(
      scope,
      identity,
      session,
      _bytes('{"a":1}\n{"b":2}\n'),
    );
    snapshot = await engine.flush(scope, identity);
    expect(remote.uploadCalls, 1);
    expect(remote.appendCalls, 1);
    expect(remote.appendOrder, ['{"b":2}\n']);
    expect(remote.textAt(scope, session), '{"a":1}\n{"b":2}\n');
    expect(snapshot.files[session.absolute]!.status, DriveSyncStatus.synced);
  });

  test(
    'append falls back to full upload when the local prefix changed',
    () async {
      final remote = FakeRemoteDriveProvider();
      var ids = 0;
      final engine = DriveSyncEngine(
        provider: remote,
        store: MemoryDriveSyncStore(),
        env: MemoryExecutionEnv(),
        operationId: () => 'op-fallback-${++ids}',
      );
      final session = DrivePath.parse('/drive/sessions/f.jsonl');
      await engine.enqueueUpload(scope, identity, session, _bytes('old-a\n'));
      await engine.flush(scope, identity);
      // New local content does not start with the remote bytes → full upload.
      await engine.enqueueUpload(
        scope,
        identity,
        session,
        _bytes('other\nnew\n'),
      );
      final snapshot = await engine.flush(scope, identity);
      expect(remote.appendCalls, 0);
      expect(remote.uploadCalls, 2);
      expect(remote.textAt(scope, session), 'other\nnew\n');
      expect(snapshot.files[session.absolute]!.status, DriveSyncStatus.synced);
    },
  );

  test('append-only session enqueue keeps ONLY the appended suffix in the '
      'durable outbox (round-trips through the payload codec)', () async {
    final remote = FakeRemoteDriveProvider();
    final store = MemoryDriveSyncStore();
    var ids = 0;
    final engine = DriveSyncEngine(
      provider: remote,
      store: store,
      env: MemoryExecutionEnv(),
      operationId: () => 'op-suffix-${++ids}',
    );
    final session = DrivePath.parse('/drive/sessions/suffix.jsonl');
    await engine.enqueueUpload(scope, identity, session, _bytes('{"a":1}\n'));
    await engine.flush(scope, identity);
    final snapshot = await engine.enqueueUpload(
      scope,
      identity,
      session,
      _bytes('{"a":1}\n{"b":2}\n'),
    );
    final head = snapshot.pending.single;
    expect(head.appendOffset, '{"a":1}\n'.length);
    expect(utf8.decode(head.bytes), '{"b":2}\n');
    expect(head.sha256, cryptoSha256(_bytes('{"a":1}\n{"b":2}\n')));
    expect(head.payloadSha256, cryptoSha256(_bytes('{"b":2}\n')));

    // Durable round-trip: the persisted payload carries the tiny suffix and
    // still verifies its own hash.
    final payload =
        jsonDecode(jsonEncode(snapshot.payloadJson())) as Map<String, Object?>;
    final decoded = DriveWorkspaceSnapshot.fromPayload(
      payload.cast<String, Object?>(),
      storageRevision: snapshot.storageRevision,
    );
    final decodedHead = decoded.pending.single;
    expect(decodedHead.appendOffset, head.appendOffset);
    expect(utf8.decode(decodedHead.bytes), '{"b":2}\n');
    expect(decodedHead.sha256, head.sha256);

    await engine.flush(scope, identity);
    expect(remote.appendCalls, 1);
    expect(remote.appendOrder, ['{"b":2}\n']);
    expect(remote.uploadCalls, 1);
    expect(remote.textAt(scope, session), '{"a":1}\n{"b":2}\n');
  });

  test(
    'stale shorter session log never overwrites the remote revision',
    () async {
      final remote = FakeRemoteDriveProvider();
      var ids = 0;
      final engine = DriveSyncEngine(
        provider: remote,
        store: MemoryDriveSyncStore(),
        env: MemoryExecutionEnv(),
        operationId: () => 'op-stale-${++ids}',
      );
      final session = DrivePath.parse('/drive/sessions/stale.jsonl');
      await engine.enqueueUpload(
        scope,
        identity,
        session,
        _bytes('{"a":1}\n{"b":2}\n'),
      );
      await engine.flush(scope, identity);
      await engine.enqueueUpload(scope, identity, session, _bytes('{"a":1}\n'));
      final snapshot = await engine.flush(scope, identity);
      expect(remote.appendCalls, 0);
      expect(remote.uploadCalls, 1);
      expect(remote.textAt(scope, session), '{"a":1}\n{"b":2}\n');
      expect(
        snapshot.files[session.absolute]!.status,
        DriveSyncStatus.conflict,
      );
    },
  );

  test('lost append response does not loop or duplicate the suffix', () async {
    final remote = FakeRemoteDriveProvider();
    var ids = 0;
    final engine = DriveSyncEngine(
      provider: remote,
      store: MemoryDriveSyncStore(),
      env: MemoryExecutionEnv(),
      operationId: () => 'op-append-lost-${++ids}',
    );
    final session = DrivePath.parse('/drive/sessions/lost.jsonl');
    await engine.enqueueUpload(scope, identity, session, _bytes('base\n'));
    await engine.flush(scope, identity);
    remote.loseNextAppendResponse = true;
    await engine.enqueueUpload(
      scope,
      identity,
      session,
      _bytes('base\nextra\n'),
    );
    final snapshot = await engine.flush(scope, identity);
    // The append committed once; the retry saw the committed content by size
    // and must neither append again nor fall back to a duplicate full upload.
    expect(remote.appendCalls, 1);
    expect(remote.textAt(scope, session), 'base\nextra\n');
    expect(snapshot.pending, isEmpty);
    expect(snapshot.files[session.absolute]!.status, DriveSyncStatus.synced);
  });

  test(
    'equal-length different suffixes from two clients are never dropped',
    () async {
      for (final auto in [false, true]) {
        final session = DrivePath.parse('/drive/sessions/race-$auto.jsonl');
        final remote = FakeRemoteDriveProvider();
        DriveSyncEngine mk(String prefix) {
          var ids = 0;
          return DriveSyncEngine(
            provider: remote,
            store: MemoryDriveSyncStore(),
            env: MemoryExecutionEnv(),
            autoResolve: auto,
            operationId: () => 'op-race-$prefix-$auto-${++ids}',
          );
        }

        // B wrote and flushed the base, so B captures its next edit as a
        // suffix operation. A pulled the base and uploads its edit whole.
        final b = mk('b');
        final a = mk('a');
        final base = _session('race', [
          (id: 'root', parent: null, text: 'base'),
        ]);
        await b.enqueueUpload(scope, identity, session, base);
        await b.flush(scope, identity);
        await a.pull(scope, identity);
        final fromA = _session('race', [
          (id: 'root', parent: null, text: 'base'),
          (id: 'a', parent: 'root', text: 'from-a'),
        ]);
        await a.enqueueUpload(scope, identity, session, fromA);
        await a.flush(scope, identity);
        final fromB = _session('race', [
          (id: 'root', parent: null, text: 'base'),
          (id: 'b', parent: 'root', text: 'from-b'),
        ]);
        expect(fromA.length, fromB.length);
        final queued = await b.enqueueUpload(scope, identity, session, fromB);
        expect(queued.pending.single.appendOffset, base.length);

        final after = await b.flush(scope, identity);
        final remoteText = remote.textAt(scope, session);
        final localB = utf8.decode(
          (await b.env.readBinaryFile(session.absolute)).getOrThrow(),
        );
        if (auto) {
          // Session merge keeps both clients' records on Drive.
          expect(remoteText, contains('from-a'), reason: 'auto=$auto');
          expect(remoteText, contains('from-b'), reason: 'auto=$auto');
          expect(after.pending, isEmpty);
        } else {
          // Without auto-resolution the conflict stays parked with B's
          // suffix still queued — nothing is completed as "identical".
          expect(remoteText, contains('from-a'));
          expect(remoteText, isNot(contains('from-b')));
          expect(
            after.pending,
            isNotEmpty,
            reason: 'B suffix must stay queued',
          );
          expect(
            after.files[session.absolute]!.status,
            DriveSyncStatus.conflict,
          );
          expect(localB, contains('from-b'));
        }
      }
    },
  );

  test('failed append falls back to full upload instead of looping', () async {
    final remote = FakeRemoteDriveProvider();
    var ids = 0;
    final engine = DriveSyncEngine(
      provider: remote,
      store: MemoryDriveSyncStore(),
      env: MemoryExecutionEnv(),
      operationId: () => 'op-append-fail-${++ids}',
    );
    final session = DrivePath.parse('/drive/sessions/fail.jsonl');
    await engine.enqueueUpload(scope, identity, session, _bytes('base\n'));
    await engine.flush(scope, identity);
    remote.appendError = const DriveProviderException(
      DriveErrorKind.transient,
      'append unsupported',
    );
    await engine.enqueueUpload(
      scope,
      identity,
      session,
      _bytes('base\nextra\n'),
    );
    final snapshot = await engine.flush(scope, identity);
    expect(remote.appendCalls, 1);
    expect(remote.uploadCalls, 2);
    expect(remote.textAt(scope, session), 'base\nextra\n');
    expect(snapshot.files[session.absolute]!.status, DriveSyncStatus.synced);
  });

  test(
    'cryptoSha256Async matches cryptoSha256 across multiple chunks',
    () async {
      final big = Uint8List.fromList(
        List<int>.generate(600 * 1024, (i) => i & 0xff),
      );
      expect(await cryptoSha256Async(big), cryptoSha256(big));
    },
  );

  test(
    'quotaExceeded and 409 upload_in_progress back off without whole-file fallback or starving other files',
    () async {
      var currentTime = DateTime.utc(2026, 12, 26, 16, 0);
      final remote = FakeRemoteDriveProvider();
      var ids = 0;
      final engine = DriveSyncEngine(
        provider: remote,
        store: MemoryDriveSyncStore(),
        env: MemoryExecutionEnv(),
        now: () => currentTime,
        operationId: () => 'op-backoff-${++ids}',
      );
      final session = DrivePath.parse('/drive/sessions/big.jsonl');
      final note = DrivePath.parse('/drive/notes/other.txt');
      await engine.enqueueUpload(scope, identity, session, _bytes('base\n'));
      await engine.flush(scope, identity);

      // 409 upload_in_progress on append must not fall back to full upload.
      remote.appendError = const DriveProviderException(
        DriveErrorKind.transient,
        'upload_in_progress',
        statusCode: 409,
      );
      await engine.enqueueUpload(
        scope,
        identity,
        session,
        _bytes('base\nextra\n'),
      );
      await engine.enqueueUpload(scope, identity, note, _bytes('hello'));

      final afterFirst = await engine.flush(
        scope,
        identity,
        respectRetryAt: true,
      );
      expect(remote.appendCalls, 1);
      // uploadCalls: 1 for session base + 1 for note (NO whole-file fallback for session!)
      expect(remote.uploadCalls, 2);
      expect(remote.textAt(scope, note), 'hello');
      expect(afterFirst.files[note.absolute]!.status, DriveSyncStatus.synced);
      expect(afterFirst.files[session.absolute]!.retryAt, isNotNull);

      // Immediate background flush while retryAt is in the future is a no-op.
      await engine.flush(scope, identity, respectRetryAt: true);
      expect(remote.appendCalls, 1);
      expect(remote.uploadCalls, 2);

      // After retryAt passes and server clears, background flush recovers.
      remote.appendError = null;
      currentTime = currentTime.add(const Duration(minutes: 1));
      final recovered = await engine.flush(
        scope,
        identity,
        respectRetryAt: true,
      );
      expect(recovered.pending, isEmpty);
      expect(recovered.files[session.absolute]!.status, DriveSyncStatus.synced);
      expect(remote.textAt(scope, session), 'base\nextra\n');
    },
  );

  test(
    '409 operation_id_conflict rotates pending operationId and self-heals on next flush',
    () async {
      final remote = FakeRemoteDriveProvider();
      var ids = 0;
      final store = MemoryDriveSyncStore();
      final engine = DriveSyncEngine(
        provider: remote,
        store: store,
        env: MemoryExecutionEnv(),
        operationId: () => 'op-rot-${++ids}',
      );
      final file = DrivePath.parse('/drive/events.jsonl');
      await engine.enqueueUpload(scope, identity, file, _bytes('first\n'));
      final before = await store.load(scope.mountKey);
      final originalId = before.pending.single.operationId;
      expect(originalId, 'op-rot-1');

      remote.forcedError = const DriveProviderException(
        DriveErrorKind.preconditionFailed,
        'operation_id_conflict: operation_id was already used for a different upload fingerprint',
        statusCode: 409,
      );
      final afterConflict = await engine.flush(scope, identity);
      expect(afterConflict.pending, hasLength(1));
      expect(afterConflict.pending.single.operationId, isNot(originalId));
      expect(
        afterConflict.files[file.absolute]!.status,
        DriveSyncStatus.syncing,
      );
      expect(afterConflict.files[file.absolute]!.retryAt, isNull);

      remote.forcedError = null;
      final healed = await engine.flush(scope, identity);
      expect(healed.pending, isEmpty);
      expect(healed.files[file.absolute]!.status, DriveSyncStatus.synced);
      expect(remote.textAt(scope, file), 'first\n');
    },
  );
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

DriveSyncEngine _autoEngine(
  FakeRemoteDriveProvider remote,
  DriveSyncStore store,
  String prefix,
) {
  var ids = 0;
  return DriveSyncEngine(
    provider: remote,
    store: store,
    env: MemoryExecutionEnv(),
    autoResolve: true,
    operationId: () => 'op-auto-$prefix-${++ids}',
  );
}

Uint8List _bytes(String text) => Uint8List.fromList(utf8.encode(text));

Uint8List _session(
  String id,
  List<({String id, String? parent, String text})> rows,
) {
  final header = <String, Object?>{
    'type': 'session',
    'version': 3,
    'id': id,
    'timestamp': '2026-01-01T00:00:00.000Z',
    'cwd': '/work',
  };
  final lines = <String>[
    jsonEncode(header),
    for (final row in rows)
      jsonEncode(<String, Object?>{
        'type': 'custom',
        'id': row.id,
        'parentId': row.parent,
        'timestamp': '2026-01-01T00:00:0${rows.indexOf(row)}.000Z',
        'customType': 'test',
        'data': <String, Object?>{'text': row.text},
      }),
  ];
  return _bytes('${lines.join('\n')}\n');
}

final class _CountingExecutionEnv extends ForwardingFs {
  _CountingExecutionEnv(super.delegate);

  int createDirCalls = 0;
  int writeCalls = 0;
  int removeCalls = 0;

  @override
  Future<Result<void, FileError>> createDir(
    String path, {
    bool recursive = true,
  }) {
    createDirCalls++;
    return super.createDir(path, recursive: recursive);
  }

  @override
  Future<Result<void, FileError>> writeBinaryFile(
    String path,
    Uint8List content,
  ) {
    writeCalls++;
    return super.writeBinaryFile(path, content);
  }

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) {
    removeCalls++;
    return super.remove(path, recursive: recursive, force: force);
  }
}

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

final class FakeRemoteDriveProvider
    implements DriveSyncProvider, DriveAppendProvider {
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
  int appendCalls = 0;
  final appendOrder = <String>[];
  int successfulUploads = 0;
  DriveProviderException? forcedError;
  bool failConflictBackups = false;
  DriveProviderException? appendError;

  /// Commits the suffix but drops the response: the retry meets the stale
  /// base_revision (preconditionFailed) after the content is already there.
  bool loseNextAppendResponse = false;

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
    if (failConflictBackups &&
        request.path.absolute.contains('/.fah/conflict-backups/')) {
      return const DriveResult.failure(
        DriveProviderException(DriveErrorKind.transient, 'backup offline'),
      );
    }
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
  Future<DriveResult<RemoteDriveItem>> append(
    DriveAppendRequest request,
  ) async {
    appendCalls++;
    if (appendError != null) return DriveResult.failure(appendError!);
    final current = _files(request.scope)[request.path.absolute];
    final currentRevision = int.tryParse(
      (current?.item.revision ?? '').replaceAll(RegExp(r'[^0-9]'), ''),
    );
    if (currentRevision != request.baseRevision) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.preconditionFailed,
          'base mismatch',
        ),
      );
    }
    final merged = Uint8List.fromList([...current!.bytes, ...request.bytes]);
    seed(request.scope, request.path, merged);
    appendOrder.add(utf8.decode(request.bytes));
    if (loseNextAppendResponse) {
      loseNextAppendResponse = false;
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.preconditionFailed,
          'response lost after commit',
        ),
      );
    }
    return DriveResult.ok(itemAt(request.scope, request.path));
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
