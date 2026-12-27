import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

/// gh-2618 — lazy (on-demand) sync mode: placeholders, hydrate, eviction.
/// The engine defaults to eager (every pre-existing behaviour is unchanged);
/// lazy mode is opt-in per construction and never downloads during `pull`
/// for placeholders (I2) — bytes arrive only through [DriveSyncEngine.hydrate].

class _FakeRecord {
  const _FakeRecord(this.item, this.bytes);
  final RemoteDriveItem item;
  final Uint8List bytes;
}

/// Self-contained fake (kept independent from the eager-mode suite so that
/// suite stays byte-identical — REG-EAGER-1). Counts download calls for I2.
/// A provider with a tiny upload cap so writes trip `markTooLarge`.
class TinyCapLazyProvider extends LazyFakeProvider {
  @override
  DriveCapabilities get capabilities => const DriveCapabilities(
    deltaCursors: true,
    conditionalWrites: true,
    revisions: true,
    hashes: true,
    move: false,
    trash: true,
    maxFileBytes: 4,
  );
}

class LazyFakeProvider implements DriveSyncProvider {
  final records = <String, _FakeRecord>{};
  final history = <RemoteDriveItem>[];
  final revisions = <String, int>{};
  int downloadCalls = 0;
  int uploadCalls = 0;
  DriveProviderException? downloadError;

  void seed(DrivePath path, Uint8List bytes) {
    final n = (revisions[path.absolute] ?? 0) + 1;
    revisions[path.absolute] = n;
    final item = RemoteDriveItem(
      path: path,
      revision: 'r$n',
      sha256: cryptoSha256(bytes),
      size: bytes.length,
      modifiedAt: DateTime.utc(2026, 1, 1),
      mime: 'text/markdown',
    );
    records[path.absolute] = _FakeRecord(item, bytes);
    history.add(item);
  }

  /// gh-2631 R5.3: seeds a remote DIRECTORY row (metadata only, size 0).
  void seedDir(DrivePath path) {
    final n = (revisions[path.absolute] ?? 0) + 1;
    revisions[path.absolute] = n;
    final item = RemoteDriveItem(
      path: path,
      revision: 'r$n',
      sha256: null,
      size: 0,
      modifiedAt: DateTime.utc(2026, 1, 1),
      isDirectory: true,
    );
    records[path.absolute] = _FakeRecord(item, Uint8List(0));
    history.add(item);
  }

  String? revisionOf(DrivePath path) => records[path.absolute]?.item.revision;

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

  @override
  Future<DriveResult<List<RemoteDriveItem>>> list(DriveListRequest r) async =>
      DriveResult.ok(records.values.map((record) => record.item).toList());

  @override
  Future<DriveResult<RemoteDriveItem>> get(
    DriveMountScope scope,
    DrivePath path,
  ) async => records[path.absolute] == null
      ? _failure(DriveErrorKind.notFound)
      : DriveResult.ok(records[path.absolute]!.item);

  @override
  Future<DriveResult<RemoteDriveDownload>> download(
    DriveMountScope scope,
    DrivePath path,
  ) async {
    downloadCalls++;
    final record = records[path.absolute];
    if (downloadError != null) {
      return DriveResult.failure(downloadError!);
    }
    return record == null
        ? _failure(DriveErrorKind.notFound)
        : DriveResult.ok(
            RemoteDriveDownload(item: record.item, bytes: record.bytes),
          );
  }

  @override
  Future<DriveResult<RemoteDriveItem>> upload(DriveUploadRequest r) async {
    uploadCalls++;
    final current = records[r.path.absolute];
    if ((current?.item.revision) != r.baseRevision) {
      return _failure(DriveErrorKind.preconditionFailed);
    }
    final n = (revisions[r.path.absolute] ?? 0) + 1;
    revisions[r.path.absolute] = n;
    final item = RemoteDriveItem(
      path: r.path,
      revision: 'r$n',
      sha256: cryptoSha256(r.bytes),
      size: r.bytes.length,
      modifiedAt: DateTime.utc(2026, 1, 2),
      mime: r.contentType,
    );
    records[r.path.absolute] = _FakeRecord(item, r.bytes);
    history.add(item);
    return DriveResult.ok(item);
  }

  @override
  Future<DriveResult<RemoteDriveItem>> delete(DriveDeleteRequest r) async {
    final n = (revisions[r.path.absolute] ?? 0) + 1;
    revisions[r.path.absolute] = n;
    final item = RemoteDriveItem(
      path: r.path,
      revision: 'r$n',
      sha256: null,
      size: 0,
      modifiedAt: DateTime.utc(2026, 1, 3),
      deleted: true,
    );
    records[r.path.absolute] = _FakeRecord(item, Uint8List(0));
    history.add(item);
    return DriveResult.ok(item);
  }

  @override
  Future<DriveResult<DriveChangesPage>> changes(DriveChangesRequest r) async {
    final offset = r.cursor == null ? 0 : int.parse(r.cursor!);
    final items = history.skip(offset).toList();
    return DriveResult.ok(
      DriveChangesPage(items: items, nextCursor: '${history.length}'),
    );
  }

  DriveResult<T> _failure<T>(DriveErrorKind kind) =>
      DriveResult.failure(DriveProviderException(kind, 'fake $kind'));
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

  DriveSyncEngine lazyEngine(
    LazyFakeProvider provider,
    DriveSyncStore store,
    ExecutionEnv env, {
    DriveUtcNow? now,
  }) => DriveSyncEngine(
    provider: provider,
    store: store,
    env: env,
    mode: DriveSyncMode.lazy,
    now: now,
  );

  test(
    'UT-TOOLARGE-1: a remote edit of a too-large local file fences into a '
    'conflict — the oversized local bytes are never overwritten (AC6)',
    () async {
      final provider = TinyCapLazyProvider()
        ..seed(DrivePath.parse('/drive/big.log'), bytesOf('remote-v1'));
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      final engine = lazyEngine(provider, store, env);
      await engine.pull(scope, identity);

      // A local write above the provider cap → marked tooLargeForDrive,
      // never uploaded, local bytes kept.
      final big = bytesOf('local-oversized-edit-that-nobody-uploads');
      await env.writeBinaryFile('/drive/big.log', big);
      final marked = await engine.markTooLarge(
        scope,
        identity,
        DrivePath.parse('/drive/big.log'),
        big.length,
      );
      expect(
        marked.files['/drive/big.log']!.status,
        DriveSyncStatus.tooLargeForDrive,
      );

      // The remote meanwhile moves to a new revision with different bytes.
      provider.seed(
        DrivePath.parse('/drive/big.log'),
        bytesOf('remote-v2-newer'),
      );

      final pulled = await engine.pull(scope, identity);
      final state = pulled.files['/drive/big.log']!;
      expect(
        state.status,
        DriveSyncStatus.conflict,
        reason: 'the stale-sha fall-through must not reach the download',
      );
      expect(state.dirty, isTrue);
      expect(
        (await env.readBinaryFile('/drive/big.log')).getOrThrow(),
        big,
        reason: 'the oversized local edit survives byte-for-byte',
      );
    },
  );

  test(
    'UT-PULL-1/IT-LAZY-1: lazy pull records placeholders, zero downloads (AC1/I2)',
    () async {
      final provider = LazyFakeProvider()
        ..seed(DrivePath.parse('/drive/report.md'), bytesOf('# report'));
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      final engine = lazyEngine(provider, store, env);

      final snapshot = await engine.pull(scope, identity);

      expect(
        provider.downloadCalls,
        0,
        reason: 'I2: pull never downloads placeholders',
      );
      final file = snapshot.files['/drive/report.md'];
      expect(file, isNotNull);
      expect(file!.status, DriveSyncStatus.cloudOnly);
      expect(
        file.contentLocal,
        isFalse,
        reason: 'placeholder carries metadata only',
      );
      expect(file.size, bytesOf('# report').length);
      expect(file.mime, 'text/markdown');
      expect(file.modifiedAt, DateTime.utc(2026, 1, 1));
      expect(file.remoteRevision, 'r1');
      expect(file.dirty, isFalse);
      expect(
        (await env.exists('/drive/report.md')).getOrThrow(),
        isFalse,
        reason: 'placeholder must not materialize local bytes',
      );
    },
  );

  test(
    'IT-LAZY-2: hydrate downloads once, writes through, second call hits local (AC2)',
    () async {
      final provider = LazyFakeProvider()
        ..seed(DrivePath.parse('/drive/report.md'), bytesOf('# report'));
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      final engine = lazyEngine(provider, store, env);
      await engine.pull(scope, identity);

      final first = await engine.hydrate(
        scope,
        identity,
        DrivePath.parse('/drive/report.md'),
      );
      expect(provider.downloadCalls, 1);
      expect(first.files['/drive/report.md']!.contentLocal, isTrue);
      expect(first.files['/drive/report.md']!.status, DriveSyncStatus.synced);
      expect(first.files['/drive/report.md']!.lastHydratedAt, isNotNull);
      final local = (await env.readBinaryFile('/drive/report.md')).getOrThrow();
      expect(utf8.decode(local), '# report');

      final second = await engine.hydrate(
        scope,
        identity,
        DrivePath.parse('/drive/report.md'),
      );
      expect(
        provider.downloadCalls,
        1,
        reason: 'second read hits the local copy',
      );
      expect(second.files['/drive/report.md']!.contentLocal, isTrue);
    },
  );

  test(
    'E7: two concurrent hydrations of one path single-flight into one download',
    () async {
      final provider = LazyFakeProvider()
        ..seed(DrivePath.parse('/drive/a.txt'), bytesOf('a'));
      final engine = lazyEngine(
        provider,
        MemoryDriveSyncStore(),
        MemoryExecutionEnv(),
      );
      await engine.pull(scope, identity);

      final results = await Future.wait([
        engine.hydrate(scope, identity, DrivePath.parse('/drive/a.txt')),
        engine.hydrate(scope, identity, DrivePath.parse('/drive/a.txt')),
      ]);
      expect(provider.downloadCalls, 1);
      for (final snapshot in results) {
        expect(snapshot.files['/drive/a.txt']!.contentLocal, isTrue);
      }
    },
  );

  test(
    'UT-SECRET-1: a hostile provider error body never reaches the store',
    () async {
      // The full production path: the JSR bridge adapter maps a hostile
      // extension error into a typed error (redacting the delivered token,
      // E5/E6); the engine persists its message as `providerDetails` — the
      // serialized snapshot must carry no token material (gh-2618 thread 5).
      const token = 'unit-test-bearer-value';
      const jwt =
          'eyJ'
          '-unit-test-jwt-payload.sig';
      final provider = JsrDriveSyncProvider(
        registration: JsrDriveProviderRegistration(
          extensionId: 'ain-drive',
          providerId: 'ain-drive',
          capabilities: const DriveProviderCapabilities(supportsChanges: true),
          methods: const {'list', 'changes', 'meta', 'download'},
          invoke: (method, args) async {
            if (method == 'changes') {
              return {
                'entries': [
                  {
                    'op': 'upsert',
                    'header': {
                      'id': 'f1',
                      'path': '/a.txt',
                      'size': 1,
                      'revision': 'r1',
                    },
                  },
                ],
                'nextCursor': null,
              };
            }
            throw DriveTransientError(
              500,
              'upstream said: Bearer $token jwt=$jwt',
            );
          },
        ),
      );
      final store = MemoryDriveSyncStore();
      final engine = DriveSyncEngine(
        provider: provider,
        store: store,
        env: MemoryExecutionEnv(),
        mode: DriveSyncMode.lazy,
      );
      await engine.pull(scope, identity);

      final snapshot = await store.load(scope.mountKey);
      final serialized = jsonEncode(snapshot.payloadJson());
      expect(serialized, isNot(contains(token)));
      expect(serialized, isNot(contains('eyJ')));
    },
  );

  test(
    'IT-LAZY-3: hydration failure is typed, state carries it, never an empty file (AC3/I1)',
    () async {
      final provider = LazyFakeProvider()
        ..seed(DrivePath.parse('/drive/a.txt'), bytesOf('a'))
        ..downloadError = const DriveProviderException(
          DriveErrorKind.providerReauthRequired,
          'session expired',
        );
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      final engine = lazyEngine(provider, store, env);
      await engine.pull(scope, identity);

      await expectLater(
        engine.hydrate(scope, identity, DrivePath.parse('/drive/a.txt')),
        throwsA(
          isA<DriveProviderException>().having(
            (e) => e.kind,
            'kind',
            DriveErrorKind.providerReauthRequired,
          ),
        ),
      );
      expect(
        (await env.exists('/drive/a.txt')).getOrThrow(),
        isFalse,
        reason: 'I1: a failed hydration must not leave an empty file',
      );
      final file = (await store.load(scope.mountKey)).files['/drive/a.txt']!;
      expect(file.status, DriveSyncStatus.providerReauthRequired);
      expect(file.contentLocal, isFalse);
      expect(file.providerDetails, 'session expired');

      // Retry after the provider recovers.
      provider.downloadError = null;
      final recovered = await engine.hydrate(
        scope,
        identity,
        DrivePath.parse('/drive/a.txt'),
      );
      expect(recovered.files['/drive/a.txt']!.status, DriveSyncStatus.synced);
    },
  );

  test(
    'IT-LAZY-3b: hash mismatch on hydrate is invalidResponse, nothing written',
    () async {
      final provider = LazyFakeProvider();
      provider.seed(DrivePath.parse('/drive/a.txt'), bytesOf('a'));
      // Corrupt the served bytes so the recorded hash no longer matches.
      provider.records['/drive/a.txt'] = _FakeRecord(
        provider.records['/drive/a.txt']!.item,
        bytesOf('tampered'),
      );
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      final engine = lazyEngine(provider, store, env);
      await engine.pull(scope, identity);

      await expectLater(
        engine.hydrate(scope, identity, DrivePath.parse('/drive/a.txt')),
        throwsA(
          isA<DriveProviderException>().having(
            (e) => e.kind,
            'kind',
            DriveErrorKind.invalidResponse,
          ),
        ),
      );
      expect((await env.exists('/drive/a.txt')).getOrThrow(), isFalse);
      expect(
        (await store.load(scope.mountKey)).files['/drive/a.txt']!.contentLocal,
        isFalse,
      );
    },
  );

  test(
    'UT-EVICT-1: eviction under budget returns only synced non-dirty content (AC5/I3)',
    () async {
      final provider = LazyFakeProvider();
      final pathA = DrivePath.parse('/drive/old.txt');
      final pathB = DrivePath.parse('/drive/mid.txt');
      final pathC = DrivePath.parse('/drive/new.txt');
      provider.seed(pathA, bytesOf('a'));
      provider.seed(pathB, bytesOf('b'));
      provider.seed(pathC, bytesOf('c'));
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      var tick = 0;
      final engine = DriveSyncEngine(
        provider: provider,
        store: store,
        env: env,
        mode: DriveSyncMode.lazy,
        operationId: () => 'op-evict-${++tick}',
        now: () => DateTime.utc(2026, 1, 1).add(Duration(minutes: tick)),
      );
      await engine.pull(scope, identity);
      await engine.hydrate(scope, identity, pathA);
      await engine.hydrate(scope, identity, pathB);
      await engine.hydrate(scope, identity, pathC);
      // Make `b` dirty: an offline edit enqueues a pending upload.
      await engine.enqueueUpload(scope, identity, pathB, bytesOf('edited'));

      final evicted = await engine.evictToBudget(scope, identity, 1);

      expect(
        evicted.files[pathA.absolute]!.contentLocal,
        isFalse,
        reason: 'oldest hydrated file is evicted first',
      );
      expect(evicted.files[pathA.absolute]!.status, DriveSyncStatus.cloudOnly);
      expect((await env.exists(pathA.absolute)).getOrThrow(), isFalse);
      expect(
        evicted.files[pathB.absolute]!.contentLocal,
        isTrue,
        reason: 'I3: dirty files are never evicted',
      );
      expect(
        evicted.files[pathC.absolute]!.contentLocal,
        isTrue,
        reason: 'recently hydrated file stays within budget',
      );
      expect(
        evicted.files[pathA.absolute]!.remoteRevision,
        isNotNull,
        reason: 'eviction returns the file to placeholder state, not deletion',
      );
    },
  );

  test(
    'IT-SYNC-1: two devices converge — B hydrates, edits, A pulls the new revision (AC4)',
    () async {
      final provider = LazyFakeProvider();
      final envA = MemoryExecutionEnv();
      final envB = MemoryExecutionEnv();
      final storeA = MemoryDriveSyncStore();
      final storeB = MemoryDriveSyncStore();
      var ids = 0;
      final a = DriveSyncEngine(
        provider: provider,
        store: storeA,
        env: envA,
        mode: DriveSyncMode.lazy,
        operationId: () => 'op-aaaa-${++ids}',
      );
      final b = DriveSyncEngine(
        provider: provider,
        store: storeB,
        env: envB,
        mode: DriveSyncMode.lazy,
        operationId: () => 'op-bbbb-${++ids}',
      );
      const deviceB = CloudIdentity(
        tenantId: 'tenant-a',
        subject: 'subject-a',
        deviceId: 'device-b',
        authGeneration: 1,
      );
      final scopeB = DriveMountScope.forIdentity(
        providerId: scope.providerId,
        connectionId: scope.connectionId,
        identity: deviceB,
      );
      expect(
        scopeB.mountKey,
        scope.mountKey,
        reason: 'same account → same namespace',
      );

      final path = DrivePath.parse('/drive/report.md');
      await a.enqueueUpload(scope, identity, path, bytesOf('v1'));
      await a.flush(scope, identity);

      final pulledB = await b.pull(scopeB, deviceB);
      expect(pulledB.files[path.absolute]!.status, DriveSyncStatus.cloudOnly);
      expect(provider.downloadCalls, 0);

      final hydrated = await b.hydrate(scopeB, deviceB, path);
      expect(hydrated.files[path.absolute]!.contentLocal, isTrue);

      await b.enqueueUpload(scopeB, deviceB, path, bytesOf('v2 from B'));
      await b.flush(scopeB, deviceB);

      // A holds hydrated content → its pull refreshes it (download expected here).
      final downloadsBefore = provider.downloadCalls;
      final pulledA = await a.pull(scope, identity);
      expect(
        provider.downloadCalls,
        greaterThan(downloadsBefore),
        reason: 'hydrated file is refreshed by pull (AC4)',
      );
      expect(
        pulledA.files[path.absolute]!.remoteRevision,
        provider.revisionOf(path),
      );
      expect(
        utf8.decode((await envA.readBinaryFile(path.absolute)).getOrThrow()),
        'v2 from B',
      );
    },
  );

  test(
    'IT-SYNC-2: concurrent edits conflict, both resolutions work (AC4)',
    () async {
      final provider = LazyFakeProvider();
      final envA = MemoryExecutionEnv();
      final storeA = MemoryDriveSyncStore();
      final envB = MemoryExecutionEnv();
      final storeB = MemoryDriveSyncStore();
      var ids = 0;
      final a = DriveSyncEngine(
        provider: provider,
        store: storeA,
        env: envA,
        mode: DriveSyncMode.lazy,
        operationId: () => 'op-aaaa-${++ids}',
      );
      final b = DriveSyncEngine(
        provider: provider,
        store: storeB,
        env: envB,
        mode: DriveSyncMode.lazy,
        operationId: () => 'op-bbbb-${++ids}',
      );
      const deviceB = CloudIdentity(
        tenantId: 'tenant-a',
        subject: 'subject-a',
        deviceId: 'device-b',
        authGeneration: 1,
      );
      final scopeB = DriveMountScope.forIdentity(
        providerId: scope.providerId,
        connectionId: scope.connectionId,
        identity: deviceB,
      );
      final path = DrivePath.parse('/drive/doc.md');
      await a.enqueueUpload(scope, identity, path, bytesOf('base'));
      await a.flush(scope, identity);
      await b.pull(scopeB, deviceB);
      await b.hydrate(scopeB, deviceB, path);

      // Both edit offline against the same base revision; A wins the race.
      await a.enqueueUpload(scope, identity, path, bytesOf('A edit'));
      await a.flush(scope, identity);
      await b.enqueueUpload(scopeB, deviceB, path, bytesOf('B edit'));
      await b.flush(scopeB, deviceB);
      final conflictB = (await storeB.load(
        scopeB.mountKey,
      )).files[path.absolute]!;
      expect(conflictB.status, DriveSyncStatus.conflict);

      // keep-local rebases B's edit on the fetched remote revision.
      await b.resolveConflictKeepLocal(scopeB, deviceB, path);
      final kept = await b.flush(scopeB, deviceB);
      expect(kept.files[path.absolute]!.status, DriveSyncStatus.synced);
      expect(utf8.decode(provider.records[path.absolute]!.bytes), 'B edit');

      // accept-remote restores the remote bytes locally. A first pulls B's
      // keep-local revision so its own edit applies cleanly.
      await a.pull(scope, identity);
      await a.enqueueUpload(scope, identity, path, bytesOf('A edit 2'));
      await a.flush(scope, identity);
      await b.enqueueUpload(scopeB, deviceB, path, bytesOf('B edit 2'));
      await b.flush(scopeB, deviceB);
      expect(
        (await storeB.load(scopeB.mountKey)).files[path.absolute]!.status,
        DriveSyncStatus.conflict,
      );
      await b.resolveConflictAcceptRemote(scopeB, deviceB, path);
      final accepted = await storeB.load(scopeB.mountKey);
      expect(accepted.files[path.absolute]!.status, DriveSyncStatus.synced);
      expect(
        utf8.decode((await envB.readBinaryFile(path.absolute)).getOrThrow()),
        'A edit 2',
      );
    },
  );

  test(
    'E8: remote tombstone drops a clean placeholder without touching the env',
    () async {
      final provider = LazyFakeProvider();
      final path = DrivePath.parse('/drive/gone.md');
      provider.seed(path, bytesOf('x'));
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      final engine = lazyEngine(provider, store, env);
      await engine.pull(scope, identity);
      expect((await store.load(scope.mountKey)).files, isNotEmpty);

      // Remote deletes it; the change feed reports the tombstone.
      provider.records[path.absolute] = _FakeRecord(
        RemoteDriveItem(
          path: path,
          revision: 'r9',
          sha256: null,
          size: 0,
          modifiedAt: DateTime.utc(2026, 1, 4),
          deleted: true,
        ),
        Uint8List(0),
      );
      provider.history.add(provider.records[path.absolute]!.item);

      final snapshot = await engine.pull(scope, identity);
      expect(
        snapshot.files.containsKey(path.absolute),
        isFalse,
        reason: 'a clean placeholder is dropped, not ghosted',
      );
    },
  );

  test(
    'REG-DUAL-1: lazy pull + hydrate-all equals the eager snapshot (semantic drift guard)',
    () async {
      Future<DriveWorkspaceSnapshot> walk(DriveSyncMode mode) async {
        final provider = LazyFakeProvider();
        provider.seed(DrivePath.parse('/drive/x.txt'), bytesOf('x'));
        provider.seed(DrivePath.parse('/drive/y.txt'), bytesOf('yy'));
        final store = MemoryDriveSyncStore();
        final env = MemoryExecutionEnv();
        var ids = 0;
        final engine = DriveSyncEngine(
          provider: provider,
          store: store,
          env: env,
          mode: mode,
          operationId: () => 'op-${++ids}',
          now: () => DateTime.utc(2026, 2, 1),
        );
        final snapshot = await engine.pull(scope, identity);
        if (mode == DriveSyncMode.lazy) {
          for (final absolute in snapshot.files.keys.toList()) {
            await engine.hydrate(scope, identity, DrivePath.parse(absolute));
          }
        }
        return store.load(scope.mountKey);
      }

      final eager = await walk(DriveSyncMode.eager);
      final lazy = await walk(DriveSyncMode.lazy);
      expect(lazy.files.keys.toSet(), eager.files.keys.toSet());
      for (final entry in eager.files.entries) {
        final left = lazy.files[entry.key]!;
        final right = entry.value;
        expect(left.status, right.status, reason: entry.key);
        expect(left.contentLocal, right.contentLocal, reason: entry.key);
        expect(left.remoteRevision, right.remoteRevision, reason: entry.key);
        expect(left.localSha256, right.localSha256, reason: entry.key);
        expect(left.dirty, right.dirty, reason: entry.key);
      }
      expect(lazy.cursor, eager.cursor);
    },
  );

  test('UT-CAS-PULL-1: a store CAS failure mid-pull applies no sandbox '
      'mutations — store-first ordering (thread PRRT_…6NMS)', () async {
    final gonePath = DrivePath.parse('/drive/gone.md');
    final stayPath = DrivePath.parse('/drive/stay.md');
    final provider = LazyFakeProvider()
      ..seed(gonePath, bytesOf('gone-v1'))
      ..seed(stayPath, bytesOf('stay-v1'));
    final store = CasRejectingStore(MemoryDriveSyncStore());
    final env = MemoryExecutionEnv();
    final engine = lazyEngine(provider, store, env);

    await engine.pull(scope, identity);
    await engine.hydrate(scope, identity, gonePath);
    await engine.hydrate(scope, identity, stayPath);

    // The remote moves while the device is offline: one file deleted,
    // one updated to new bytes.
    await provider.delete(
      DriveDeleteRequest(
        scope: scope,
        path: gonePath,
        operationId: 'op-cas-del-1',
      ),
    );
    provider.seed(stayPath, bytesOf('stay-v2-updated'));
    final stayV1 = (await env.readBinaryFile(stayPath.absolute)).getOrThrow();
    // Every save from the pull's CAS save on is rejected (a writer that
    // keeps winning) — a single rejection is retried by the rebase commit.
    store.failFromCall = 4; // after pull+2 hydrates.

    await expectLater(
      engine.pull(scope, identity),
      throwsA(isA<DriveStoreConcurrencyException>()),
    );

    expect(
      store.saveCalls,
      greaterThanOrEqualTo(4),
      reason: 'the CAS save rejected',
    );
    expect(
      (await env.exists(gonePath.absolute)).getOrThrow(),
      isTrue,
      reason:
          'the deferred env.remove must never run past a failed CAS '
          'save — the bytes must not be stranded behind a stale '
          'contentLocal=true row',
    );
    expect(
      (await env.readBinaryFile(stayPath.absolute)).getOrThrow(),
      stayV1,
      reason:
          'the deferred download write must never run past a failed '
          'CAS save',
    );
  });

  test(
    'UT-CHANGES-3a: the no-changes fallback sweep drops a clean placeholder '
    'whose path vanished from the full listing (thread PRRT_…6NPw)',
    () async {
      final pathA = DrivePath.parse('/drive/alive.md');
      final pathB = DrivePath.parse('/drive/removed.md');
      final provider = FallbackListingProvider()
        ..seed(pathA, bytesOf('a'))
        ..seed(pathB, bytesOf('b'));
      final store = MemoryDriveSyncStore();
      final env = MemoryExecutionEnv();
      final engine = lazyEngine(provider, store, env);

      await engine.pull(scope, identity); // placeholders for a + b
      provider.records.remove(
        '/drive/removed.md',
      ); // deleted remotely; the listing
      // seam carries no tombstones.

      final pulled = await engine.pull(scope, identity);

      expect(
        pulled.files.containsKey('/drive/removed.md'),
        isFalse,
        reason: 'no ghost placeholder — the remotely deleted row is dropped',
      );
      expect(pulled.files['/drive/alive.md'], isNotNull);
      expect(
        provider.downloadCalls,
        0,
        reason: 'the sweep is metadata-only, like the changes path',
      );
      expect(
        (await env.exists(pathB.absolute)).getOrThrow(),
        isFalse,
        reason: 'a never-materialized placeholder leaves no bytes to remove',
      );
    },
  );

  test('UT-CHANGES-3b: the fallback sweep fences a dirty entry into a conflict '
      '— local bytes survive (thread PRRT_…6NPw)', () async {
    final pathA = DrivePath.parse('/drive/edited.md');
    final provider = FallbackListingProvider()
      ..seed(pathA, bytesOf('remote-v1'));
    final store = MemoryDriveSyncStore();
    final env = MemoryExecutionEnv();
    final engine = lazyEngine(provider, store, env);

    await engine.pull(scope, identity);
    final localEdit = bytesOf('local-offline-edit');
    await engine.enqueueUpload(scope, identity, pathA, localEdit);
    provider.records.remove('/drive/edited.md'); // deleted remotely

    final pulled = await engine.pull(scope, identity);

    final state = pulled.files['/drive/edited.md']!;
    expect(
      state.status,
      DriveSyncStatus.conflict,
      reason: 'the same fence the deleted-changes path uses',
    );
    expect(state.dirty, isTrue);
    expect(
      (await env.readBinaryFile(pathA.absolute)).getOrThrow(),
      localEdit,
      reason: 'the offline edit is never dropped by the sweep',
    );
  });

  test(
    'an absent remote delete drains instead of blocking later uploads',
    () async {
      final provider = NotFoundDeleteProvider();
      final store = MemoryDriveSyncStore();
      final engine = lazyEngine(provider, store, MemoryExecutionEnv());
      final missing = DrivePath.parse('/drive/messages/old_main');
      final later = DrivePath.parse('/drive/sessions/latest.jsonl');

      await engine.enqueueDelete(scope, identity, missing);
      await engine.enqueueUpload(
        scope,
        identity,
        later,
        bytesOf('new session'),
      );
      final flushed = await engine.flush(scope, identity);

      expect(flushed.pending, isEmpty);
      expect(provider.records[later.absolute], isNotNull);
      expect(flushed.files[later.absolute]!.status, DriveSyncStatus.synced);
    },
  );

  test('UT-CHANGES-3c: the fallback sweep removes hydrated bytes through the '
      'same deferred fence as the changes path (thread PRRT_…6NPw)', () async {
    final pathA = DrivePath.parse('/drive/hydrated.md');
    final provider = FallbackListingProvider()
      ..seed(pathA, bytesOf('remote-v1'));
    final store = MemoryDriveSyncStore();
    final env = MemoryExecutionEnv();
    final engine = lazyEngine(provider, store, env);

    await engine.pull(scope, identity);
    await engine.hydrate(scope, identity, pathA);
    expect(
      (await env.exists(pathA.absolute)).getOrThrow(),
      isTrue,
      reason: 'precondition: hydrated bytes are on the device',
    );
    provider.records.remove('/drive/hydrated.md'); // deleted remotely

    final pulled = await engine.pull(scope, identity);

    expect(
      (await env.exists(pathA.absolute)).getOrThrow(),
      isFalse,
      reason: 'the deletion reaches the sandbox after the store save',
    );
    expect(
      pulled.files['/drive/hydrated.md']!.status,
      DriveSyncStatus.synced,
      reason: 'same state the changes path records for a clean delete',
    );

    final replayed = await engine.pull(scope, identity);
    expect(
      replayed.files['/drive/hydrated.md']!.toJson(),
      pulled.files['/drive/hydrated.md']!.toJson(),
      reason: 'the same full-listing absence must not restamp lastSyncedAt',
    );
  });

  // gh-2631 R5.3 (carried fix): remote directory items land as directory
  // placeholders — metadata rows (size 0, contentLocal=false) the Files
  // listing presents as folders; never downloaded, never evicted.
  test('UT-DIR-PLACEHOLDER-1: a remote directory item records a directory '
      'placeholder without any download', () async {
    final provider = LazyFakeProvider()
      ..seedDir(DrivePath.parse('/drive/projects'))
      ..seed(DrivePath.parse('/drive/projects/plan.md'), bytesOf('plan'));
    final store = MemoryDriveSyncStore();
    final engine = lazyEngine(provider, store, MemoryExecutionEnv());

    final snapshot = await engine.pull(scope, identity);
    final dir = snapshot.files['/drive/projects'];
    expect(dir, isNotNull);
    expect(dir!.isDirectory, isTrue);
    expect(dir.status, DriveSyncStatus.cloudOnly);
    expect(dir.contentLocal, isFalse);
    expect(dir.size, 0);
    expect(provider.downloadCalls, 0);
  });

  test('UT-DIR-PLACEHOLDER-2: a changed directory row updates the '
      'placeholder metadata and never downloads', () async {
    final provider = LazyFakeProvider()
      ..seedDir(DrivePath.parse('/drive/projects'));
    final store = MemoryDriveSyncStore();
    final env = MemoryExecutionEnv();
    final engine = lazyEngine(provider, store, env);
    await engine.pull(scope, identity);
    expect(provider.downloadCalls, 0);

    // Second pull with a moved revision — still metadata-only.
    provider.history.add(
      RemoteDriveItem(
        path: DrivePath.parse('/drive/projects'),
        revision: 'r9',
        sha256: null,
        size: 0,
        modifiedAt: DateTime.utc(2026, 2, 2),
        isDirectory: true,
      ),
    );
    final second = await engine.pull(scope, identity);
    final dir = second.files['/drive/projects'];
    expect(dir!.remoteRevision, 'r9');
    expect(dir.modifiedAt, DateTime.utc(2026, 2, 2));
    expect(provider.downloadCalls, 0);
  });

  test('UT-DIR-PLACEHOLDER-3: a deleted directory placeholder drops without '
      'touching the sandbox', () async {
    final provider = LazyFakeProvider()
      ..seedDir(DrivePath.parse('/drive/projects'));
    final store = MemoryDriveSyncStore();
    final env = MemoryExecutionEnv();
    final engine = lazyEngine(provider, store, env);
    await engine.pull(scope, identity);

    provider.history.add(
      RemoteDriveItem(
        path: DrivePath.parse('/drive/projects'),
        revision: 'rX',
        sha256: null,
        size: 0,
        modifiedAt: DateTime.utc(2026),
        isDirectory: true,
        deleted: true,
      ),
    );
    final after = await engine.pull(scope, identity);
    expect(after.files.containsKey('/drive/projects'), isFalse);
    expect(provider.downloadCalls, 0);
  });
}

final class NotFoundDeleteProvider extends LazyFakeProvider {
  @override
  Future<DriveResult<RemoteDriveItem>> delete(DriveDeleteRequest r) async =>
      const DriveResult.failure(
        DriveProviderException(DriveErrorKind.notFound, 'no drive item'),
      );
}

/// gh-2618 thread PRRT_…6NPw: mimics the JSR adapter while the extension has
/// no `changes` method (ain #217 pending) — every pull answers with the FULL
/// live listing (no tombstones, no delta cursor).
class FallbackListingProvider extends LazyFakeProvider {
  @override
  DriveCapabilities get capabilities => const DriveCapabilities(
    deltaCursors: false,
    conditionalWrites: true,
    revisions: true,
    hashes: true,
    move: false,
    trash: true,
    maxFileBytes: 1024 * 1024,
  );

  @override
  Future<DriveResult<DriveChangesPage>> changes(DriveChangesRequest r) async =>
      DriveResult.ok(
        DriveChangesPage(
          items: records.values.map((record) => record.item).toList(),
          fullListing: true,
        ),
      );
}

/// A store that rejects the Nth [DriveSyncStore.save] with
/// [DriveStoreConcurrencyException] (two web tabs on IndexedDB) and passes
/// everything else through to an in-memory record.
class CasRejectingStore implements DriveSyncStore {
  CasRejectingStore(this._inner, {this.failOnCall = 0});
  final DriveSyncStore _inner;

  /// 1-based index of the save() call to reject; 0 = never reject.
  int failOnCall;

  /// 1-based index from which every save() call is rejected; 0 = never.
  int failFromCall = 0;
  int saveCalls = 0;

  @override
  Future<DriveWorkspaceSnapshot> load(String scopeKey) => _inner.load(scopeKey);

  @override
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) async {
    saveCalls++;
    if (saveCalls == failOnCall ||
        (failFromCall > 0 && saveCalls >= failFromCall)) {
      throw DriveStoreConcurrencyException(snapshot.scopeKey);
    }
    return _inner.save(
      snapshot,
      expectedStorageRevision: expectedStorageRevision,
    );
  }
}
