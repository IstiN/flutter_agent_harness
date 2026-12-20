// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Cross-device session deletion sync (post-#382):
///
/// * a remote Drive delete signal evicts loaded sessions whose persisted
///   files are gone from the fresh disk listing, WITHOUT deleting them;
/// * the active slot leaves the deleted session immediately and picks the
///   first remaining loaded session in fresh persisted order (or opens the
///   freshest remaining persisted row / mints fresh when none are loaded);
/// * local active deletion uses the same fresh-order fallback and claims
///   the returned row before the ownership lease handoff network delay;
/// * brand-new unsaved chats and files still on disk are never evicted.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_test/flutter_test.dart';

final AgentConfig _config = AgentConfig(
  providerKind: 'test',
  modelId: 'test-model',
  baseUrl: 'https://example.com',
  apiKey: '',
);

StreamFunction _singleTextResponse(String text) {
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    final message = AssistantMessage(
      content: [TextContent(text: text)],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.now(),
    );
    stream.push(DoneEvent(reason: StopReason.stop, message: message));
    stream.end();
    return stream;
  };
}

/// Existing fake lease fixture shape (session_lease_lifecycle_test): owns
/// paths, records release calls, and gates a chosen session's NEXT acquire.
final class _LeaseController implements SessionLeaseStore {
  final Map<String, SessionLease> _owners = {};
  final Map<String, List<Completer<LeaseAcquire?>>> _gates = {};

  final List<String> acquireCalls = [];
  final List<String> releaseCalls = [];

  Set<String> get ownedPaths => _owners.keys.toSet();
  String path(SessionMetadata metadata) => sidecarPath(metadata.path);

  Completer<LeaseAcquire?> gateNext(String sessionId) {
    final gate = Completer<LeaseAcquire?>();
    _gates.putIfAbsent(sessionId, () => []).add(gate);
    return gate;
  }

  Future<void> waitForAcquire(String sessionId, int count) async {
    for (var i = 0; i < 1000; i++) {
      if (acquireCalls.where((id) => id == sessionId).length >= count) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    fail('session $sessionId never reached $count acquires');
  }

  @override
  String sidecarPath(String sessionFilePath) => '$sessionFilePath.lease';

  @override
  Future<LeaseAcquire> acquire({
    required String sessionFilePath,
    required String sessionId,
    required String host,
    required String bootId,
    required int pid,
    String? sessionName,
  }) async {
    acquireCalls.add(sessionId);
    final gates = _gates[sessionId];
    if (gates != null && gates.isNotEmpty) {
      final forced = await gates.removeAt(0).future;
      if (forced != null) return forced;
    }
    final path = sidecarPath(sessionFilePath);
    final existing = _owners[path];
    if (existing != null && existing.bootId != bootId) {
      return LeaseBlocked(existing);
    }
    final now = DateTime.utc(2026).toIso8601String();
    final lease = SessionLease(
      host: host,
      sessionId: sessionId,
      pid: pid,
      bootId: bootId,
      heartbeatAt: now,
      acquiredAt: now,
    );
    _owners[path] = lease;
    return LeaseAcquired(lease);
  }

  @override
  Future<LeaseInspect> inspect(String sessionFilePath) async {
    final lease = _owners[sessionFilePath];
    return lease == null ? LeaseInspect.free() : LeaseInspect.live(lease);
  }

  @override
  Future<LeaseBeat> heartbeat(String sessionFilePath, String bootId) async {
    final lease = _owners[sessionFilePath];
    if (lease == null || lease.bootId != bootId) {
      return LeaseBeatLost(lease);
    }
    return const LeaseBeatRenewed();
  }

  @override
  Future<void> release(String sessionFilePath, String bootId) async {
    releaseCalls.add(sessionFilePath);
    if (_owners[sessionFilePath]?.bootId == bootId) {
      _owners.remove(sessionFilePath);
    }
  }
}

void main() {
  late Directory tmp;
  late LocalExecutionEnv env;
  late String sessionsRoot;
  late JsonlSessionRepo repo;
  late _LeaseController leases;
  late StreamController<void> signal;
  late FlutterSessionManager manager;
  final services = <AgentService>[];

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('fah_remote_delete_');
    env = LocalExecutionEnv(cwd: tmp.path);
    sessionsRoot = '${tmp.path}/sessions';
    Directory(sessionsRoot).createSync(recursive: true);
    repo = JsonlSessionRepo(fs: env, sessionsRoot: sessionsRoot);
    leases = _LeaseController();
    signal = StreamController<void>.broadcast();
    manager = FlutterSessionManager(
      env: env,
      sessionsRoot: sessionsRoot,
      repo: repo,
      leaseStore: leases,
      includeSharedSessionRoots: false,
      externalContentChanged: signal.stream,
    );
  });

  tearDown(() async {
    manager.dispose();
    for (final service in services) {
      service.dispose();
    }
    services.clear();
    await signal.close();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  AgentService service() {
    final result = AgentService(
      agent: Agent(
        model: Model(
          id: 'test-model',
          api: 'test-api',
          provider: 'test',
          baseUrl: 'https://example.com',
          contextWindow: 100000,
          maxTokens: 4096,
        ),
        systemPrompt: 'You are Fa.',
        streamFunction: _singleTextResponse('ok'),
        toolRegistry: ToolRegistry(const []),
      ),
      env: env,
      sessionsRoot: sessionsRoot,
      config: _config,
      watchExternalSessions: false,
      includeSharedSessionRoots: false,
    );
    services.add(result);
    return result;
  }

  Future<SessionMetadata> persist(String id, String text) async {
    final session = await repo.create(
      JsonlSessionCreateOptions(
        id: id,
        cwd: 'work',
        metadata: const {'agent': 'fa', 'model': 'test-model'},
      ),
    );
    await session.appendMessage(UserMessage.text(text));
    final metadata = await session.getMetadata();
    // Distinct mtimes/creation stamps so fresh listing order is stable.
    await Future<void>.delayed(const Duration(milliseconds: 25));
    return metadata;
  }

  Future<FlutterManagedSession> open(SessionMetadata metadata) =>
      manager.openSession(
        metadata,
        config: _config,
        serviceFactory: () async => service(),
      );

  Future<void> deliverRemoteSignal() async {
    signal.add(null);
    await pumpEventQueue();
    await manager.debugAwaitRemoteReconcile();
  }

  test('remote deletion of the ACTIVE loaded session evicts it, selects the '
      'fresh-order remaining row, changes the content service and drops the '
      'row from the listing', () async {
    final keepB = await persist('keep-b-older', 'older kept transcript');
    final keepA = await persist('keep-a-newer', 'newer kept transcript');
    final gone = await persist('gone-active', 'deleted transcript');

    // Insertion order keepA -> keepB -> gone. After removing `gone`,
    // `_sessions.values.last` is keepB while fresh listing order starts
    // with keepA.
    final keepAService = (await open(keepA)).service;
    final keepBService = (await open(keepB)).service;
    final goneService = (await open(gone)).service;
    expect(manager.activeId, gone.id);
    expect(identical(manager.active!.service, goneService), isTrue);
    expect(
      manager.sessions.map((s) => s.id),
      containsAll([keepA.id, keepB.id, gone.id]),
    );

    // The other device deleted the file on Drive; local disk reflects it.
    await File(gone.path).delete();
    var notified = 0;
    manager.addListener(() => notified++);

    await deliverRemoteSignal();

    expect(manager.sessions.map((s) => s.id), isNot(contains(gone.id)));
    expect(
      manager.sessions.map((s) => s.id),
      containsAll([keepA.id, keepB.id]),
    );
    expect(manager.activeId, keepA.id);
    expect(
      identical(manager.active!.service, keepAService),
      isTrue,
      reason: 'content service switches away from the deleted chat',
    );
    expect(identical(manager.active!.service, keepBService), isFalse);
    expect(identical(manager.active!.service, goneService), isFalse);
    expect(
      manager.active!.service.messages.last.content,
      contains('newer kept transcript'),
    );
    expect(
      (await manager.listPersistedSessions()).map((m) => m.id),
      isNot(contains(gone.id)),
    );
    expect(
      (await manager.listPersistedSessions()).map((m) => m.id),
      containsAll([keepA.id, keepB.id]),
    );
    expect(leases.ownedPaths, contains(leases.path(keepA)));
    expect(leases.ownedPaths, isNot(contains(leases.path(gone))));
    expect(leases.releaseCalls, contains(leases.path(gone)));
    expect(notified, greaterThan(0));
    // Eviction never re-deletes a file that is already gone.
    expect(File(gone.path).existsSync(), isFalse);
  });

  test('remote deletion of an inactive loaded session evicts it and releases '
      'its held lease without touching the active chat', () async {
    final inactive = await persist('inactive-gone', 'inactive transcript');
    final active = await persist('active-keep', 'active transcript');

    final inactiveOpened = await open(inactive);
    // A background streaming session keeps its lease until drained; make
    // the inactive one hold its claim so eviction is what releases it.
    inactiveOpened.service.isStreaming = true;
    inactiveOpened.service.notify();
    final activeOpened = await open(active);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(manager.activeId, active.id);
    expect(leases.ownedPaths, contains(leases.path(inactive)));
    expect(leases.ownedPaths, contains(leases.path(active)));

    await File(inactive.path).delete();
    var notified = 0;
    manager.addListener(() => notified++);

    await deliverRemoteSignal();

    expect(manager.sessions.map((s) => s.id), isNot(contains(inactive.id)));
    expect(manager.sessions.map((s) => s.id), contains(active.id));
    expect(manager.activeId, active.id);
    expect(identical(manager.active!.service, activeOpened.service), isTrue);
    expect(leases.ownedPaths, isNot(contains(leases.path(inactive))));
    expect(leases.releaseCalls, contains(leases.path(inactive)));
    expect(leases.ownedPaths, contains(leases.path(active)));
    expect(
      (await manager.listPersistedSessions()).map((m) => m.id),
      isNot(contains(inactive.id)),
    );
    expect(notified, greaterThan(0));
  });

  test(
    'active remote deletion with no other loaded session opens the '
    'freshest remaining persisted row via the pre-delete service config',
    () async {
      final older = await persist('persisted-older', 'older remaining');
      final next = await persist('persisted-next', 'freshest remaining');
      final gone = await persist('gone-only-loaded', 'deleted active');

      final goneService = (await open(gone)).service;
      expect(manager.sessions.map((s) => s.id), [gone.id]);

      await File(gone.path).delete();
      await deliverRemoteSignal();

      expect(manager.sessions.map((s) => s.id), isNot(contains(gone.id)));
      expect(manager.activeId, next.id);
      expect(manager.active!.service, isNot(same(goneService)));
      expect(
        manager.active!.service.messages.last.content,
        contains('freshest remaining'),
      );
      expect(manager.sessions.map((s) => s.id), containsAll([next.id]));
      expect(
        (await manager.listPersistedSessions()).map((m) => m.id),
        containsAll([older.id, next.id]),
      );
      expect(
        (await manager.listPersistedSessions()).map((m) => m.id),
        isNot(contains(gone.id)),
      );
      expect(leases.ownedPaths, contains(leases.path(next)));
      expect(leases.ownedPaths, isNot(contains(leases.path(gone))));
    },
  );

  test('active remote deletion with no remaining rows mints a fresh session '
      'when the pre-delete config is available', () async {
    final gone = await persist('gone-last-row', 'last transcript');
    final goneService = (await open(gone)).service;
    await File(gone.path).delete();

    await deliverRemoteSignal();

    expect(manager.active, isNotNull);
    expect(manager.activeId, isNot(gone.id));
    expect(manager.active!.service, isNot(same(goneService)));
    expect(manager.sessions.map((s) => s.id), isNot(contains(gone.id)));
    expect(manager.sessions.map((s) => s.id), contains(manager.activeId));
    expect(await manager.listPersistedSessions(), isEmpty);
    expect(leases.ownedPaths, isNot(contains(leases.path(gone))));
  });

  test(
    'local active deletion falls back to the first fresh-order loaded row '
    'and claims active/notifies before the fallback lease handoff settles',
    () async {
      final older = await persist('local-older', 'older local');
      final fresh = await persist('local-fresh', 'fresh local');
      final gone = await persist('local-gone', 'deleted local active');

      // Insertion order fresh -> older -> gone. After deleting `gone`,
      // _sessions.values.last is `older` while fresh listing starts `fresh`.
      final freshOpened = await open(fresh);
      final olderOpened = await open(older);
      final goneOpened = await open(gone);
      expect(manager.activeId, gone.id);
      expect(freshOpened.service, isNot(same(olderOpened.service)));

      final fallbackGate = leases.gateNext(fresh.id);
      var notified = 0;
      manager.addListener(() => notified++);

      final deleting = manager.deleteSession(gone.id);
      await leases.waitForAcquire(fresh.id, 2);

      // While the fallback's ownership lease is still gated: the deleted
      // chat has already left active, the replacement row is selected, and
      // listeners were notified.
      expect(manager.activeId, fresh.id);
      expect(identical(manager.active!.service, freshOpened.service), isTrue);
      expect(manager.sessions.map((s) => s.id), isNot(contains(gone.id)));
      expect(
        manager.sessions.map((s) => s.id),
        containsAll([fresh.id, older.id]),
      );
      expect(notified, greaterThan(0));
      expect(
        (await manager.listPersistedSessions()).map((m) => m.id),
        isNot(contains(gone.id)),
      );

      fallbackGate.complete(null);
      await deleting;

      expect(manager.activeId, fresh.id);
      expect(
        manager.active!.service.messages.last.content,
        contains('fresh local'),
      );
      expect(identical(manager.active!.service, goneOpened.service), isFalse);
      expect(leases.ownedPaths, contains(leases.path(fresh)));
      expect(leases.ownedPaths, isNot(contains(leases.path(gone))));
      expect(File(gone.path).existsSync(), isFalse);
    },
  );

  test('a blocked/foreign fallback still leaves the returned row active and '
      'attached in forwarding mode', () async {
    final older = await persist('blocked-older', 'older fallback');
    final fresh = await persist('blocked-fresh', 'fresh fallback');
    final gone = await persist('blocked-gone', 'deleted active');

    final freshOpened = await open(fresh);
    await open(older);
    await open(gone);
    final gate = leases.gateNext(fresh.id);
    final deleting = manager.deleteSession(gone.id);
    await leases.waitForAcquire(fresh.id, 2);
    expect(manager.activeId, fresh.id);

    gate.complete(
      LeaseBlocked(
        SessionLease(
          host: 'cli',
          sessionId: fresh.id,
          pid: 999,
          bootId: 'foreign-boot',
          heartbeatAt: DateTime.utc(2026).toIso8601String(),
          acquiredAt: DateTime.utc(2026).toIso8601String(),
        ),
      ),
    );
    await deleting;

    expect(manager.activeId, fresh.id);
    expect(identical(manager.active!.service, freshOpened.service), isTrue);
    expect(manager.active!.service.isRunningAgentAttached, isTrue);
    expect(
      manager.active!.service.messages.last.content,
      contains('fresh fallback'),
    );
  });

  test(
    'a brand-new unsaved chat is never evicted by a remote empty listing',
    () async {
      final created = await manager.createSession(
        config: _config,
        serviceFactory: () async => service(),
      );
      expect(created.service.sessionFile, isNull);
      expect(manager.activeId, created.id);

      await deliverRemoteSignal();

      expect(manager.sessions.map((s) => s.id), contains(created.id));
      expect(manager.activeId, created.id);
      expect(identical(manager.active!.service, created.service), isTrue);
      expect(await manager.listPersistedSessions(), isEmpty);
    },
  );

  test('concurrent remote signals serialize and cannot double-evict the same '
      'session', () async {
    final keep = await persist('serial-keep', 'keep');
    final gone = await persist('serial-gone', 'gone');
    await open(keep);
    await open(gone);
    await File(gone.path).delete();

    signal.add(null);
    signal.add(null);
    signal.add(null);
    await pumpEventQueue();
    await manager.debugAwaitRemoteReconcile();

    expect(manager.sessions.map((s) => s.id), [keep.id]);
    expect(manager.activeId, keep.id);
    expect(
      leases.releaseCalls.where((p) => p == leases.path(gone)),
      hasLength(1),
    );
  });
}
