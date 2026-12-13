import 'package:fa/services/flutter_session_manager.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _RetryLeaseStore implements SessionLeaseStore {
  _RetryLeaseStore(this.outcomes);

  final List<Object> outcomes;
  var acquireCalls = 0;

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
}
