import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'drive_sync_lazy_test.dart';

/// Phase 1 lock split: network I/O runs outside the short store mutex, so
/// hydration and outbox capture proceed while a flush/pull waits on the
/// provider, and a pull never writes stale remote bytes over a newer local
/// mutation.
class _GatedProvider extends LazyFakeProvider {
  Completer<void>? uploadGate;
  Completer<void>? uploadStarted;
  Completer<void>? changesGate;
  Completer<void>? changesStarted;
  Completer<void>? downloadGate;
  Completer<void>? downloadStarted;
  final uploadedPaths = <String>[];

  @override
  Future<DriveResult<RemoteDriveItem>> upload(DriveUploadRequest r) async {
    uploadedPaths.add(r.path.absolute);
    final gate = uploadGate;
    if (gate != null) {
      uploadStarted?.complete();
      uploadStarted = null;
      await gate.future;
    }
    return super.upload(r);
  }

  @override
  Future<DriveResult<DriveChangesPage>> changes(DriveChangesRequest r) async {
    final gate = changesGate;
    if (gate != null) {
      changesStarted?.complete();
      changesStarted = null;
      await gate.future;
    }
    return super.changes(r);
  }

  @override
  Future<DriveResult<RemoteDriveDownload>> download(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    final gate = downloadGate;
    if (gate != null) {
      downloadStarted?.complete();
      downloadStarted = null;
      await gate.future;
    }
    return super.download(scope, path);
  }
}

class _CountingStore implements DriveSyncStore {
  _CountingStore(this._inner);
  final DriveSyncStore _inner;
  int loads = 0;

  @override
  Future<DriveWorkspaceSnapshot> load(String scopeKey) {
    loads++;
    return _inner.load(scopeKey);
  }

  @override
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) => _inner.save(snapshot, expectedStorageRevision: expectedStorageRevision);
}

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
  Uint8List bytesOf(String text) => Uint8List.fromList(utf8.encode(text));
  const timeout = Duration(seconds: 2);

  test('hydrate completes while a slow flush waits on the network', () async {
    final placeholder = DrivePath.parse('/drive/cloud.md');
    final local = DrivePath.parse('/drive/local.md');
    final provider = _GatedProvider()..seed(placeholder, bytesOf('cloud'));
    final store = MemoryDriveSyncStore();
    final env = MemoryExecutionEnv();
    final engine = DriveSyncEngine(
      provider: provider,
      store: store,
      env: env,
      mode: DriveSyncMode.lazy,
    );
    await engine.pull(scope, identity);
    await engine.enqueueUpload(scope, identity, local, bytesOf('local'));

    provider.uploadGate = Completer<void>();
    provider.uploadStarted = Completer<void>();
    final flush = engine.flush(scope, identity);
    await provider.uploadStarted!.future;

    final hydrated = await engine
        .hydrate(scope, identity, placeholder)
        .timeout(timeout);
    expect(hydrated.files[placeholder.absolute]!.contentLocal, isTrue);
    expect(
      utf8.decode(
        (await env.readBinaryFile(placeholder.absolute)).getOrThrow(),
      ),
      'cloud',
    );

    // Outbox capture also proceeds while the upload is in flight.
    final other = DrivePath.parse('/drive/other.md');
    await engine
        .enqueueUpload(scope, identity, other, bytesOf('other'))
        .timeout(timeout);

    provider.uploadGate!.complete();
    await flush;
    final snapshot = await store.load(scope.mountKey);
    expect(snapshot.files[placeholder.absolute]!.contentLocal, isTrue);
    expect(
      snapshot.pending.any((op) => op.path.absolute == other.absolute) ||
          snapshot.files[other.absolute]?.remoteRevision != null,
      isTrue,
      reason: 'the upload captured during the flush is not dropped',
    );
  });

  test('hydrate completes while a slow pull waits on the network', () async {
    final placeholder = DrivePath.parse('/drive/cloud.md');
    final provider = _GatedProvider()..seed(placeholder, bytesOf('cloud'));
    final store = MemoryDriveSyncStore();
    final env = MemoryExecutionEnv();
    final engine = DriveSyncEngine(
      provider: provider,
      store: store,
      env: env,
      mode: DriveSyncMode.lazy,
    );
    await engine.pull(scope, identity);

    provider.changesGate = Completer<void>();
    provider.changesStarted = Completer<void>();
    final pull = engine.pull(scope, identity);
    await provider.changesStarted!.future;

    await engine.hydrate(scope, identity, placeholder).timeout(timeout);
    expect(
      utf8.decode(
        (await env.readBinaryFile(placeholder.absolute)).getOrThrow(),
      ),
      'cloud',
    );

    provider.changesGate!.complete();
    await pull;
    final pulled = await store.load(scope.mountKey);
    expect(
      pulled.files[placeholder.absolute]!.contentLocal,
      isTrue,
      reason: 'the pull commit must not revert a hydration that landed',
    );
  });

  test('concurrent flush calls send the head operation once', () async {
    final local = DrivePath.parse('/drive/local.md');
    final provider = _GatedProvider();
    final store = MemoryDriveSyncStore();
    final env = MemoryExecutionEnv();
    final engine = DriveSyncEngine(
      provider: provider,
      store: store,
      env: env,
      mode: DriveSyncMode.lazy,
    );
    await engine.enqueueUpload(scope, identity, local, bytesOf('local'));

    provider.uploadGate = Completer<void>();
    provider.uploadStarted = Completer<void>();
    final first = engine.flush(scope, identity);
    await provider.uploadStarted!.future;
    final second = engine.flush(scope, identity);
    provider.uploadGate!.complete();
    provider.uploadGate = null;
    await Future.wait<Object?>([first, second]);
    expect(provider.uploadedPaths, [local.absolute]);
    expect((await store.load(scope.mountKey)).pending, isEmpty);
  });

  test(
    'a local write during a slow pull is not clobbered by stale pull bytes',
    () async {
      final path = DrivePath.parse('/drive/sessions/s.jsonl');
      final provider = _GatedProvider()..seed(path, bytesOf('remote-v1'));
      final store = MemoryDriveSyncStore();
      final inner = MemoryExecutionEnv();
      final engine = DriveSyncEngine(
        provider: provider,
        store: store,
        env: inner,
        mode: DriveSyncMode.eager,
      );
      await engine.pull(scope, identity);
      expect(
        utf8.decode((await inner.readBinaryFile(path.absolute)).getOrThrow()),
        'remote-v1',
      );
      final env = HydratingEnv(
        inner: inner,
        engine: engine,
        scope: scope,
        identity: identity,
        sandboxRoot: '/',
      );

      provider.seed(path, bytesOf('remote-v2'));
      provider.changesGate = Completer<void>();
      provider.changesStarted = Completer<void>();
      final pull = engine.pull(scope, identity);
      await provider.changesStarted!.future;

      // The agent appends locally while the pull is in flight; capture is
      // deliberately NOT awaited before the pull resumes.
      (await inner.writeBinaryFile(
        path.absolute,
        bytesOf('local-newer'),
      )).getOrThrow();
      engine.noteLocalMutation(path);

      provider.changesGate!.complete();
      await pull;
      expect(
        utf8.decode((await inner.readBinaryFile(path.absolute)).getOrThrow()),
        'local-newer',
      );
      expect(env, isNotNull);
    },
  );

  test(
    'concurrent enqueue, hydrate and flush keep every snapshot change',
    () async {
      final placeholder = DrivePath.parse('/drive/cloud.md');
      final provider = _GatedProvider()..seed(placeholder, bytesOf('cloud'));
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      final engine = DriveSyncEngine(
        provider: provider,
        store: store,
        env: env,
        mode: DriveSyncMode.lazy,
      );
      await engine.pull(scope, identity);

      provider.uploadGate = Completer<void>();
      provider.uploadStarted = Completer<void>();
      final a = DrivePath.parse('/drive/a.md');
      await engine.enqueueUpload(scope, identity, a, bytesOf('a'));
      final flush = engine.flush(scope, identity);
      await provider.uploadStarted!.future;

      final writes = <Future<void>>[];
      for (var i = 0; i < 6; i++) {
        final p = DrivePath.parse('/drive/w$i.md');
        writes.add(engine.enqueueUpload(scope, identity, p, bytesOf('w$i')));
      }
      final hydrate = engine.hydrate(scope, identity, placeholder);
      provider.uploadGate!.complete();
      provider.uploadGate = null;
      await Future.wait<Object?>([...writes, hydrate, flush]);
      await engine.flush(scope, identity);

      final snapshot = await store.load(scope.mountKey);
      for (var i = 0; i < 6; i++) {
        expect(
          provider.records.containsKey('/drive/w$i.md'),
          isTrue,
          reason: 'w$i uploaded',
        );
      }
      expect(provider.records.containsKey(a.absolute), isTrue);
      expect(snapshot.pending, isEmpty);
      expect(snapshot.files[placeholder.absolute]!.contentLocal, isTrue);
    },
  );

  test(
    'HydratingEnv metadata calls use the snapshot cache until a save',
    () async {
      final placeholder = DrivePath.parse('/drive/cloud.md');
      final provider = _GatedProvider()..seed(placeholder, bytesOf('cloud'));
      final store = _CountingStore(MemoryDriveSyncStore());
      final inner = MemoryExecutionEnv();
      final engine = DriveSyncEngine(
        provider: provider,
        store: store,
        env: inner,
        mode: DriveSyncMode.lazy,
      );
      await engine.pull(scope, identity);
      final env = HydratingEnv(
        inner: inner,
        engine: engine,
        scope: scope,
        identity: identity,
        sandboxRoot: '/',
      );

      await env.exists('/cloud.md');
      final before = env.debugSnapshotLoads;
      for (var i = 0; i < 5; i++) {
        expect((await env.exists('/cloud.md')).getOrThrow(), isTrue);
        expect((await env.fileInfo('/cloud.md')).isOk, isTrue);
        expect((await env.listDir('/')).isOk, isTrue);
      }
      expect(env.debugSnapshotLoads - before, 0);

      await engine.hydrate(scope, identity, placeholder);
      await env.exists('/cloud.md');
      expect(
        env.debugSnapshotLoads - before,
        1,
        reason: 'a snapshot save invalidates the cache exactly once',
      );
    },
  );
}
