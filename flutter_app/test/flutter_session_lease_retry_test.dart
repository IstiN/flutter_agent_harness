import 'dart:async';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/cloud/drive_session_lease_store.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _RetryLeaseStore implements SessionLeaseStore {
  _RetryLeaseStore(this.outcomes);

  final List<Object> outcomes;
  var acquireCalls = 0;
  Future<LeaseAcquire>? nextAcquireResult;

  SessionLease get _lease => SessionLease(
    host: 'app',
    sessionId: 'session',
    pid: 1,
    bootId: 'boot',
    heartbeatAt: DateTime.utc(2026).toIso8601String(),
    acquiredAt: DateTime.utc(2026).toIso8601String(),
  );

  @override
  Future<LeaseAcquire> acquire({
    required String sessionFilePath,
    required String sessionId,
    required String host,
    required String bootId,
    required int pid,
    String? sessionName,
  }) async {
    acquireCalls++;
    final next = nextAcquireResult;
    if (next != null) {
      nextAcquireResult = null;
      return next;
    }
    final outcome = outcomes.isEmpty
        ? LeaseUnenforced(_lease)
        : outcomes.removeAt(0);
    if (outcome is Exception) throw outcome;
    return outcome as LeaseAcquire;
  }

  @override
  String sidecarPath(String sessionFilePath) => '$sessionFilePath.lease.json';

  @override
  Future<LeaseInspect> inspect(String sessionFilePath) async =>
      LeaseInspect.free();

  @override
  Future<LeaseBeat> heartbeat(String sessionFilePath, String bootId) async =>
      const LeaseBeatRenewed();

  @override
  Future<void> release(String sessionFilePath, String bootId) async {}
}

/// Minimal drive whose uploads either fail retryably or wait under test
/// control. Counters cover every provider request made by a failing lease
/// acquire: one list, one open/upload and one abort.
final class _RetryDrive implements RemoteDriveProvider {
  var listCalls = 0;
  var openUploadCalls = 0;
  var abortCalls = 0;
  var pauseUploads = false;
  final pendingUploads = <Completer<DriveItemMeta>>[];
  Object uploadError = const DriveTransientError(409, 'upload_in_progress');

  @override
  String get providerId => 'retry-test';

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
    listCalls++;
    return DriveListResult(items: const [], hasMore: false);
  }

  @override
  Future<DriveUploadHandle> openUpload(DriveUploadIntent intent) async {
    openUploadCalls++;
    return _RetryUploadHandle(this);
  }

  @override
  Stream<List<int>> download(String id, {String? revision}) =>
      throw UnimplementedError();

  @override
  Future<DriveItemMeta> meta(String id) => throw UnimplementedError();

  @override
  Future<List<DriveItemVersion>> versions(String id) =>
      throw UnimplementedError();

  @override
  Future<DriveItemMeta> rename(String id, String newPath, {String? ifMatch}) =>
      throw UnimplementedError();

  @override
  Future<void> delete(String id, {String? baseRevision}) =>
      throw UnimplementedError();

  @override
  Future<DriveChangeBatch> changes(String cursor) => throw UnimplementedError();

  @override
  Future<DriveQuota> quota() => throw UnimplementedError();
}

final class _RetryUploadHandle implements DriveUploadHandle {
  _RetryUploadHandle(this.drive);

  final _RetryDrive drive;

  @override
  Future<DriveItemMeta> upload(Stream<List<int>> body) async {
    await for (final _ in body) {
      // Drain the one-chunk lease payload like a real upload.
    }
    if (drive.pauseUploads) {
      final pending = Completer<DriveItemMeta>();
      drive.pendingUploads.add(pending);
      return pending.future;
    }
    throw drive.uploadError;
  }

  @override
  Future<void> abort() async {
    drive.abortCalls++;
  }
}

void main() {
  late MemoryExecutionEnv env;
  late JsonlSessionRepo repo;
  late SessionMetadata metadata;

  setUp(() async {
    env = MemoryExecutionEnv(cwd: '/work');
    repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final session = await repo.create(
      const JsonlSessionCreateOptions(id: 'session', cwd: '/work'),
    );
    metadata = await session.getMetadata();
  });

  FlutterSessionManager manager(SessionLeaseStore? store) =>
      FlutterSessionManager(
        env: env,
        sessionsRoot: '/sessions',
        repo: repo,
        leaseStore: store,
      );

  test(
    'an acquired retry holds one claim and later ticks stand down',
    () async {
      final lease = SessionLease(
        host: 'app',
        sessionId: 'session',
        pid: 1,
        bootId: 'boot',
        heartbeatAt: DateTime.utc(2026).toIso8601String(),
        acquiredAt: DateTime.utc(2026).toIso8601String(),
      );
      final store = _RetryLeaseStore([LeaseAcquired(lease)]);
      final mgr = manager(store);
      addTearDown(mgr.dispose);

      await mgr.debugDriveLeaseRetry(metadata);
      await mgr.debugDriveLeaseRetry(metadata);

      expect(store.acquireCalls, 1);
      expect(store.outcomes, isEmpty);
    },
  );

  test(
    'blocked, transient, failed and refused retries keep their contract',
    () async {
      final lease = SessionLease(
        host: 'cli',
        sessionId: 'session',
        pid: 2,
        bootId: 'other',
        heartbeatAt: DateTime.utc(2026).toIso8601String(),
        acquiredAt: DateTime.utc(2026).toIso8601String(),
      );
      final store = _RetryLeaseStore([
        LeaseBlocked(lease),
        LeaseUnenforced(lease),
        StateError('offline'),
        const LeaseRefused(LeaseRefuseReason.publishFailed),
      ]);
      final mgr = manager(store);
      addTearDown(mgr.dispose);

      for (var i = 0; i < 4; i++) {
        await mgr.debugDriveLeaseRetry(metadata);
      }

      expect(store.acquireCalls, 4);
      expect(store.outcomes, isEmpty);
    },
  );

  test('a concurrent tick cannot overlap an in-flight acquire', () async {
    final store = _RetryLeaseStore([]);
    final mgr = manager(store);
    addTearDown(mgr.dispose);
    final pending = Completer<LeaseAcquire>();
    store.nextAcquireResult = pending.future;

    final first = mgr.debugDriveLeaseRetry(metadata);
    await mgr.debugDriveLeaseRetry(metadata);

    expect(store.acquireCalls, 1);
    pending.complete(LeaseUnenforced(store._lease));
    await first;

    await mgr.debugDriveLeaseRetry(metadata);
    expect(store.acquireCalls, 2, reason: 'completion releases the slot');
  });

  testWidgets(
    'scheduled retries use capped exponential backoff with one failed '
    'upload per tick',
    (tester) async {
      final drive = _RetryDrive();
      final mgr = manager(DriveSessionLeaseStore(provider: () => drive));
      try {
        mgr.debugScheduleDriveLeaseRetry(metadata);
        var attempts = 0;

        Future<void> advanceToNextAttempt(Duration delay) async {
          await tester.pump(delay - const Duration(milliseconds: 1));
          expect(drive.openUploadCalls, attempts);
          expect(drive.listCalls, attempts);
          await tester.pump(const Duration(milliseconds: 1));
          attempts++;
          expect(drive.openUploadCalls, attempts);
          expect(drive.listCalls, attempts);
          expect(drive.abortCalls, attempts);
        }

        expect(drive.openUploadCalls, 0, reason: 'no immediate retry');
        for (final delay in const [
          Duration(seconds: 1),
          Duration(seconds: 2),
          Duration(seconds: 4),
          Duration(seconds: 8),
          Duration(seconds: 16),
          Duration(seconds: 30),
          Duration(seconds: 30),
        ]) {
          await advanceToNextAttempt(delay);
        }
        expect(attempts, 7);
      } finally {
        mgr.dispose();
      }
    },
  );

  testWidgets(
    'a slow scheduled acquire never overlaps and dispose stops its chain',
    (tester) async {
      final drive = _RetryDrive()..pauseUploads = true;
      final mgr = manager(DriveSessionLeaseStore(provider: () => drive));
      var disposed = false;
      try {
        mgr.debugScheduleDriveLeaseRetry(metadata);
        await tester.pump(const Duration(seconds: 1));
        expect(drive.openUploadCalls, 1);
        expect(drive.pendingUploads, hasLength(1));

        await tester.pump(const Duration(minutes: 2));
        expect(
          drive.openUploadCalls,
          1,
          reason: 'no periodic tick fires while the upload is pending',
        );

        drive.pendingUploads.single.completeError(drive.uploadError);
        await tester.pump();
        expect(drive.abortCalls, 1);
        await tester.pump(const Duration(milliseconds: 1999));
        expect(drive.openUploadCalls, 1);
        await tester.pump(const Duration(milliseconds: 1));
        expect(drive.openUploadCalls, 2);
        expect(drive.pendingUploads, hasLength(2));

        mgr.dispose();
        disposed = true;
        drive.pendingUploads.last.completeError(drive.uploadError);
        await tester.pump();
        await tester.pump(const Duration(minutes: 2));
        expect(drive.openUploadCalls, 2);
        expect(drive.abortCalls, 2);
      } finally {
        if (!disposed) mgr.dispose();
      }
    },
  );

  test('the retry budget stops at thirty acquire attempts', () async {
    final store = _RetryLeaseStore([]);
    final mgr = manager(store);
    addTearDown(mgr.dispose);

    for (var i = 0; i < 31; i++) {
      await mgr.debugDriveLeaseRetry(metadata);
    }

    expect(store.acquireCalls, 30);
  });

  test('a missing lease store is a quiet no-op', () async {
    final mgr = manager(null);
    addTearDown(mgr.dispose);
    await mgr.debugDriveLeaseRetry(metadata);
  });

  test(
    'foreign inspect and drive lease-loss seams cover their contracts',
    () async {
      final driveStore = DriveSessionLeaseStore(provider: () => _RetryDrive());
      final inspecting = manager(driveStore);
      addTearDown(inspecting.dispose);
      expect(await inspecting.debugLiveForeignDriveLease(metadata), isNull);

      final lease = SessionLease(
        host: 'cli',
        sessionId: 'session',
        pid: 2,
        bootId: 'other',
        heartbeatAt: DateTime.utc(2026).toIso8601String(),
        acquiredAt: DateTime.utc(2026).toIso8601String(),
      );
      final store = _RetryLeaseStore([
        LeaseAcquired(lease),
        LeaseAcquired(lease),
      ]);
      final mgr = manager(store);
      addTearDown(mgr.dispose);
      await mgr.debugDriveLeaseRetry(metadata);
      await mgr.debugOnDriveLeaseLost(metadata.id, null);
      await mgr.debugDriveLeaseRetry(metadata);
      await mgr.debugOnDriveLeaseLost(metadata.id, lease);
    },
  );

  test('per-turn drive lease activation opens the session as writer', () async {
    final store = DriveSessionLeaseStore(provider: () => _RetryDrive());
    final mgr = manager(store);
    addTearDown(mgr.dispose);
    final service = AgentService(
      agent: Agent(
        model: Model(
          id: 'test-model',
          api: 'test-api',
          provider: 'test',
          baseUrl: 'https://example.com',
          contextWindow: 100000,
          maxTokens: 4096,
        ),
        systemPrompt: 'test',
        streamFunction: (model, context, {cancelToken}) {
          final stream = AssistantMessageEventStream();
          stream.end();
          return stream;
        },
        toolRegistry: ToolRegistry(const []),
      ),
      env: env,
      sessionsRoot: '/sessions',
      repo: repo,
      watchExternalSessions: false,
      includeSharedSessionRoots: false,
    );
    addTearDown(service.dispose);
    await mgr.openSession(
      metadata,
      config: AgentConfig(
        providerKind: 'test',
        modelId: 'test-model',
        baseUrl: 'https://example.com',
        apiKey: '',
      ),
      serviceFactory: () => service,
    );
    expect(mgr.activeId, 'session');
    // Re-selecting the loaded slot takes the reacquire path (per-turn lease).
    await mgr.switchTo('session');
    expect(mgr.activeId, 'session');
  });
}
