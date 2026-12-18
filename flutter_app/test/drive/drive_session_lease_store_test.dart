import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/services/cloud/drive_session_lease_store.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

/// A drive with the platform's create-if-absent + base-revision CAS.
final class _FakeDrive implements RemoteDriveProvider {
  _FakeDrive(this.now);

  final DateTime Function() now;
  final Map<String, DriveItemMeta> _meta = <String, DriveItemMeta>{};
  final Map<String, Uint8List> _bytes = <String, Uint8List>{};
  int _seq = 0;
  bool offline = false;
  bool forceHasMore = false;
  bool supportsMetadataTouch = false;
  int listCalls = 0;
  int openUploadCalls = 0;
  int renameCalls = 0;
  int abortCalls = 0;
  Object? uploadError;
  Object? abortError;

  void _guard() {
    if (offline) throw StateError('drive offline');
  }

  void seedFile(String path) {
    final id = 'seed-${++_seq}';
    _meta[path] = DriveItemMeta(
      id: id,
      path: path,
      name: path.split('/').last,
      isFolder: false,
      size: 1,
      revision: 'seed-$_seq',
      modifiedAt: now().toUtc(),
    );
    _bytes[id] = Uint8List.fromList([0]);
  }

  @override
  String get providerId => 'fake';

  @override
  DriveProviderCapabilities get capabilities =>
      const DriveProviderCapabilities();

  @override
  Future<DriveListResult> list(
    String folderPath, {
    bool recursive = false,
    int? limit,
    int offset = 0,
  }) async {
    _guard();
    listCalls++;
    final prefix = folderPath == '/' ? '/' : '$folderPath/';
    final all = [
      for (final entry in _meta.entries)
        if (entry.key.startsWith(prefix)) entry.value,
    ];
    if (forceHasMore && all.isNotEmpty) {
      return DriveListResult(items: List.filled(100, all.first), hasMore: true);
    }
    final start = forceHasMore
        ? 0
        : offset > all.length
        ? all.length
        : offset;
    final end = forceHasMore
        ? all.length
        : limit == null || start + limit > all.length
        ? all.length
        : start + limit;
    return DriveListResult(
      items: all.sublist(start, end),
      hasMore: forceHasMore || end < all.length,
    );
  }

  @override
  Future<DriveUploadHandle> openUpload(DriveUploadIntent intent) async {
    _guard();
    openUploadCalls++;
    final existing = _meta[intent.path];
    if (intent.baseRevision == null) {
      if (existing != null) throw StateError('409 already exists');
    } else if (existing == null || existing.revision != intent.baseRevision) {
      throw StateError('409 revision moved');
    }
    return _FakeHandle(this, intent);
  }

  Future<DriveItemMeta> commit(
    DriveUploadIntent intent,
    Stream<List<int>> body,
  ) async {
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in body) {
      buffer.add(chunk);
    }
    final error = uploadError;
    if (error != null) throw error;
    final revision = 'r${++_seq}';
    final meta = DriveItemMeta(
      id: _meta[intent.path]?.id ?? 'id-$_seq',
      path: intent.path,
      name: intent.path.split('/').last,
      isFolder: false,
      size: buffer.length,
      revision: revision,
      modifiedAt: now().toUtc(),
    );
    _meta[intent.path] = meta;
    _bytes[meta.id] = buffer.takeBytes();
    return meta;
  }

  @override
  Stream<List<int>> download(String id, {String? revision}) async* {
    _guard();
    yield _bytes[id]!;
  }

  @override
  Future<DriveItemMeta> meta(String id) async {
    _guard();
    return _meta.values.firstWhere((item) => item.id == id);
  }

  @override
  Future<void> delete(String id, {String? baseRevision}) async {
    _guard();
    final entry = _meta.entries.firstWhere((item) => item.value.id == id);
    if (baseRevision != null && entry.value.revision != baseRevision) {
      throw StateError('409 revision moved');
    }
    _bytes.remove(id);
    _meta.remove(entry.key);
  }

  @override
  Future<DriveChangeBatch> changes(String cursor) async =>
      throw UnimplementedError();

  @override
  Future<List<DriveItemVersion>> versions(String id) async =>
      throw UnimplementedError();

  @override
  Future<DriveItemMeta> rename(
    String id,
    String newPath, {
    String? ifMatch,
  }) async {
    _guard();
    renameCalls++;
    if (!supportsMetadataTouch) throw UnimplementedError();
    final entry = _meta.entries.firstWhere((item) => item.value.id == id);
    if (ifMatch != null && entry.value.revision != ifMatch) {
      throw StateError('409 revision moved');
    }
    if (entry.key != newPath) throw UnimplementedError();
    final current = entry.value;
    final touched = DriveItemMeta(
      id: current.id,
      path: current.path,
      name: current.name,
      isFolder: current.isFolder,
      size: current.size,
      revision: current.revision,
      sha256: current.sha256,
      modifiedAt: now().toUtc(),
    );
    _meta[newPath] = touched;
    return touched;
  }

  @override
  Future<DriveQuota> quota() async => throw UnimplementedError();
}

final class _FakeHandle implements DriveUploadHandle {
  _FakeHandle(this._drive, this._intent);

  final _FakeDrive _drive;
  final DriveUploadIntent _intent;

  @override
  Future<DriveItemMeta> upload(Stream<List<int>> body) =>
      _drive.commit(_intent, body);

  @override
  Future<void> abort() async {
    _drive.abortCalls++;
    final error = _drive.abortError;
    if (error != null) throw error;
  }
}

void main() {
  late _FakeDrive drive;
  late DateTime clock;
  DriveSessionLeaseStore store() =>
      DriveSessionLeaseStore(provider: () => drive, now: () => clock);

  setUp(() {
    clock = DateTime.utc(2026, 12, 10);
    drive = _FakeDrive(() => clock);
  });

  Future<LeaseAcquire> acquire(
    DriveSessionLeaseStore store, {
    required String bootId,
    String path = '/sessions/s1.jsonl',
  }) => store.acquire(
    sessionFilePath: path,
    sessionId: 's1',
    host: 'app',
    bootId: bootId,
    pid: 1,
  );

  test(
    'a duplicated tab with the same bootId cannot steal a live claim',
    () async {
      final a = store();
      final b = store();
      expect(await acquire(a, bootId: 'tab-copy'), isA<LeaseAcquired>());
      final blocked = await acquire(b, bootId: 'tab-copy');
      expect(blocked, isA<LeaseBlocked>());
      // Same bootId still reclaims once the claim is stale.
      clock = clock.add(const Duration(seconds: 60));
      expect(await acquire(b, bootId: 'tab-copy'), isA<LeaseAcquired>());
    },
  );

  test(
    'a second driver is blocked while the first holds a live lease',
    () async {
      final a = store();
      final b = store();
      expect(await acquire(a, bootId: 'A'), isA<LeaseAcquired>());
      expect(await acquire(b, bootId: 'B'), isA<LeaseBlocked>());
    },
  );

  test('the heartbeat keeps the lease alive; release hands it over', () async {
    final a = store();
    final b = store();
    await acquire(a, bootId: 'A');
    clock = clock.add(const Duration(seconds: 10));
    expect(
      await a.heartbeat('/sessions/s1.jsonl', 'A'),
      isA<LeaseBeatRenewed>(),
    );
    clock = clock.add(const Duration(seconds: 10));
    expect(await acquire(b, bootId: 'B'), isA<LeaseBlocked>());
    await a.release('/sessions/s1.jsonl', 'A');
    expect(await acquire(b, bootId: 'B'), isA<LeaseAcquired>());
  });

  test(
    'metadata-touch heartbeats avoid uploads and stay foreign-live',
    () async {
      drive.supportsMetadataTouch = true;
      final a = store();
      expect(await acquire(a, bootId: 'A'), isA<LeaseAcquired>());
      final originalBytes = drive._bytes.values.single;
      final originalRevision = drive._meta.values.single.revision;
      expect(drive.openUploadCalls, 1, reason: 'initial create only');

      // The JSON heartbeat is now stale. Only modifiedAt can keep this owner
      // live, on both the cached and the read-then-refresh heartbeat paths.
      clock = clock.add(const Duration(seconds: 70));
      expect(
        await a.heartbeat('/sessions/s1.jsonl', 'A'),
        isA<LeaseBeatRenewed>(),
      );
      expect(drive.renameCalls, 1);
      expect(drive.openUploadCalls, 1, reason: 'cached touch opens no upload');
      expect(await acquire(store(), bootId: 'B'), isA<LeaseBlocked>());

      clock = clock.add(const Duration(seconds: 10));
      expect(
        await store().heartbeat('/sessions/s1.jsonl', 'A'),
        isA<LeaseBeatRenewed>(),
      );
      expect(drive.renameCalls, 2);
      expect(
        drive.openUploadCalls,
        1,
        reason: 'non-cached touch opens no upload',
      );
      expect(drive._bytes.values.single, same(originalBytes));
      expect(drive._meta.values.single.revision, originalRevision);
      expect(
        (await store().inspect('/sessions/s1.jsonl')).state,
        LeaseState.live,
      );
      expect(await acquire(store(), bootId: 'B'), isA<LeaseBlocked>());
    },
  );

  test('a non-advancing metadata touch falls back to content upload', () async {
    drive.supportsMetadataTouch = true;
    final a = store();
    await acquire(a, bootId: 'A');

    // No clock advance: rename succeeds but returns the old modifiedAt.
    expect(
      await a.heartbeat('/sessions/s1.jsonl', 'A'),
      isA<LeaseBeatRenewed>(),
    );
    expect(drive.renameCalls, 1);
    expect(drive.openUploadCalls, 2);
  });

  test('providers without metadata touch retain the upload fallback', () async {
    final a = store();
    await acquire(a, bootId: 'A');
    clock = clock.add(const Duration(seconds: 10));
    expect(
      await a.heartbeat('/sessions/s1.jsonl', 'A'),
      isA<LeaseBeatRenewed>(),
    );
    expect(drive.renameCalls, 1);
    expect(drive.openUploadCalls, 2);

    clock = clock.add(const Duration(seconds: 10));
    expect(
      await store().heartbeat('/sessions/s1.jsonl', 'A'),
      isA<LeaseBeatRenewed>(),
    );
    expect(drive.renameCalls, 2);
    expect(drive.openUploadCalls, 3);
  });

  test('a stale lease is taken over', () async {
    await acquire(store(), bootId: 'A');
    clock = clock.add(const Duration(minutes: 5));
    expect(await acquire(store(), bootId: 'B'), isA<LeaseAcquired>());
  });

  test('a foreign heartbeat is reported as lost', () async {
    final a = store();
    await acquire(a, bootId: 'A');
    await store().release('/sessions/s1.jsonl', 'A');
    await acquire(store(), bootId: 'B');
    expect(await a.heartbeat('/sessions/s1.jsonl', 'A'), isA<LeaseBeatLost>());
  });

  test('heartbeat and release work through the sidecar path', () async {
    final a = store();
    await acquire(a, bootId: 'A');
    final sidecar = a.sidecarPath('/sessions/s1.jsonl');
    clock = clock.add(const Duration(seconds: 10));
    expect(await a.heartbeat(sidecar, 'A'), isA<LeaseBeatRenewed>());
    // The heartbeat refreshed the REAL claim: the lease is still live.
    clock = clock.add(const Duration(seconds: 10));
    expect(await acquire(store(), bootId: 'B'), isA<LeaseBlocked>());
    await a.release(sidecar, 'A');
    expect(await acquire(store(), bootId: 'B'), isA<LeaseAcquired>());
  });

  test('an unreachable drive never blocks the user (fail-open)', () async {
    drive.offline = true;
    expect(await acquire(store(), bootId: 'A'), isA<LeaseUnenforced>());
    expect(await store().inspect('/sessions/s1.jsonl'), isA<LeaseInspect>());
    expect(
      (await store().inspect('/sessions/s1.jsonl')).state,
      LeaseState.free,
    );
  });

  test(
    'a failed upload aborts its handle and preserves the original error',
    () async {
      await acquire(store(), bootId: 'A');
      final uploadFailure = StateError('original upload failure');
      drive.uploadError = uploadFailure;
      drive.abortError = StateError('abort failure must stay hidden');

      // A fresh store takes the non-cached heartbeat path: exactly one write.
      final beat = await store().heartbeat('/sessions/s1.jsonl', 'A');

      expect(drive.abortCalls, 1);
      expect(beat, isA<LeaseBeatIoFailed>());
      final failure = (beat as LeaseBeatIoFailed).error;
      expect(failure.message, contains('$uploadFailure'));
      expect(failure.message, isNot(contains('abort failure')));
    },
  );

  test(
    'a retryable upload failure opens only one upload per acquire',
    () async {
      drive.uploadError = const DriveTransientError(409, 'upload_in_progress');

      final result = await acquire(store(), bootId: 'A');

      expect(result, isA<LeaseUnenforced>());
      expect(drive.openUploadCalls, 1);
      expect(drive.abortCalls, 1);
      expect(drive.listCalls, 1, reason: 'no immediate second acquire loop');
    },
  );

  test('two sessions in one store keep independent cached claims', () async {
    final a = store();
    await acquire(a, bootId: 'A', path: '/sessions/s1.jsonl');
    await acquire(a, bootId: 'A', path: '/sessions/s2.jsonl');
    await a.release('/sessions/s1.jsonl', 'A');

    expect((await a.inspect('/sessions/s2.jsonl')).state, LeaseState.live);
    expect(
      await a.heartbeat('/sessions/s2.jsonl', 'A'),
      isA<LeaseBeatRenewed>(),
    );
    expect(
      await acquire(store(), bootId: 'B', path: '/sessions/s2.jsonl'),
      isA<LeaseBlocked>(),
    );
  });

  test('lease lookup paginates beyond the 100-item platform cap', () async {
    for (var i = 0; i < 120; i++) {
      drive.seedFile('/sessions/a-$i.jsonl');
    }
    final a = store();
    await acquire(a, bootId: 'A');
    expect((await a.inspect('/sessions/s1.jsonl')).state, LeaseState.live);
    expect(await acquire(store(), bootId: 'B'), isA<LeaseBlocked>());
  });

  test('a misbehaving backend stops after 200 lease-list pages', () async {
    drive.seedFile('/sessions/a.jsonl');
    drive.forceHasMore = true;
    await store().inspect('/sessions/s1.jsonl');
    expect(drive.listCalls, 200);
  });

  test('heartbeat cadence stays inside each store staleness budget', () {
    final fileStore = FileSessionLeaseStore(env: MemoryExecutionEnv());
    expect(
      sessionLeaseHeartbeatInterval(fileStore),
      const Duration(seconds: 5),
    );
    expect(
      sessionLeaseHeartbeatInterval(fileStore) < fileStore.staleAfter,
      isTrue,
    );
    expect(sessionLeaseHeartbeatInterval(store()), const Duration(seconds: 15));
  });

  test('the claim lives next to the session in the drive namespace', () {
    expect(
      DriveSessionLeaseStore.leasePathFor('/sessions/s1.jsonl'),
      '/sessions/s1.jsonl.lease.json',
    );
    expect(
      DriveSessionLeaseStore.leasePathFor('/drive/sessions/s1.jsonl'),
      '/sessions/s1.jsonl.lease.json',
    );
    expect(store().sidecarPath('/sessions/s1.jsonl'), contains('.lease.json'));
    // The driver passes the sidecar path back into heartbeat/release:
    // resolving it again must not append a second suffix.
    expect(
      DriveSessionLeaseStore.leasePathFor('/sessions/s1.jsonl.lease.json'),
      '/sessions/s1.jsonl.lease.json',
    );
    expect(jsonEncode({'ok': true}), isNotEmpty);
  });
}
