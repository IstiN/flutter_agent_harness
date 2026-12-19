// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/session_lease_host_stub.dart'
    if (dart.library.io) 'package:fa/services/session_lease_host_io.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final AgentConfig _config = AgentConfig(
  providerKind: 'test',
  modelId: 'test-model',
  baseUrl: 'https://example.com',
  apiKey: '',
);

AssistantMessage _assistant(Model model, String text) => AssistantMessage(
  content: [TextContent(text: text)],
  api: model.api,
  provider: model.provider,
  model: model.id,
  usage: Usage.zero,
  stopReason: StopReason.stop,
  timestamp: DateTime.now(),
);

StreamFunction _immediateResponse(String text) {
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    stream.push(
      DoneEvent(reason: StopReason.stop, message: _assistant(model, text)),
    );
    stream.end();
    return stream;
  };
}

final class _LeaseController implements SessionLeaseStore {
  final Map<String, SessionLease> _owners = {};
  final Map<String, List<Completer<LeaseAcquire?>>> _gates = {};

  final List<String> acquireCalls = [];
  final List<String> releaseCalls = [];
  final List<String> heartbeatCalls = [];

  Set<String> get ownedPaths => _owners.keys.toSet();
  String path(SessionMetadata metadata) => sidecarPath(metadata.path);

  Completer<LeaseAcquire?> gateNext(String sessionId) {
    final gate = Completer<LeaseAcquire?>();
    _gates.putIfAbsent(sessionId, () => []).add(gate);
    return gate;
  }

  Future<void> waitForAcquire(String sessionId, [int count = 1]) async {
    while (acquireCalls.where((id) => id == sessionId).length < count) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> installForeign(SessionMetadata metadata) async {
    final result = await acquire(
      sessionFilePath: metadata.path,
      sessionId: metadata.id,
      host: 'cli',
      bootId: 'foreign-boot',
      pid: 999,
    );
    expect(result, isA<LeaseAcquired>());
  }

  Future<void> releaseForeign(SessionMetadata metadata) =>
      release(path(metadata), 'foreign-boot');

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
    heartbeatCalls.add(sessionFilePath);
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
  late MemoryExecutionEnv env;
  late JsonlSessionRepo repo;
  late _LeaseController leases;
  final managers = <FlutterSessionManager>[];
  final services = <AgentService>[];

  setUp(() {
    debugSingleProcessAppHost = null;
    env = MemoryExecutionEnv(cwd: '/work');
    repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    leases = _LeaseController();
  });

  tearDown(() {
    FlutterSessionManager.debugOpenSessionGate = null;
    for (final manager in managers) {
      manager.dispose();
    }
    for (final service in services) {
      service.dispose();
    }
    managers.clear();
    services.clear();
  });

  FlutterSessionManager buildManager() {
    final result = FlutterSessionManager(
      env: env,
      sessionsRoot: '/sessions',
      repo: repo,
      leaseStore: leases,
    );
    managers.add(result);
    return result;
  }

  AgentService service({StreamFunction? streamFunction}) {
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
        systemPrompt: 'test',
        streamFunction: streamFunction ?? _immediateResponse('ok'),
        toolRegistry: ToolRegistry(const []),
      ),
      env: env,
      sessionsRoot: '/sessions',
      repo: repo,
      watchExternalSessions: false,
      includeSharedSessionRoots: false,
    );
    services.add(result);
    return result;
  }

  Future<SessionMetadata> persisted(String id) async {
    final session = await repo.create(
      JsonlSessionCreateOptions(id: id, cwd: '/work'),
    );
    return session.getMetadata();
  }

  Future<FlutterManagedSession> open(
    FlutterSessionManager manager,
    SessionMetadata metadata,
  ) => manager.openSession(metadata, config: _config, serviceFactory: service);

  Future<void> flush() async {
    for (var i = 0; i < 4; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test(
    'idle openSession(existing) and switchTo retain only the active lease',
    () async {
      final a = await persisted('a');
      final b = await persisted('b');
      final manager = buildManager();
      await open(manager, a);
      await open(manager, b);
      expect(leases.ownedPaths, {leases.path(b)});

      await manager.openSession(
        a,
        config: _config,
        serviceFactory: () => throw StateError('existing slot must be reused'),
      );
      expect(manager.activeId, 'a');
      expect(leases.ownedPaths, {leases.path(a)});

      await manager.switchTo('b');
      expect(manager.activeId, 'b');
      expect(leases.ownedPaths, {leases.path(b)});
      await manager.switchTo('a');
      expect(leases.ownedPaths, {leases.path(a)});
    },
  );

  test(
    'background streaming retains its lease until the final idle drain',
    () async {
      final a = await persisted('a');
      final b = await persisted('b');
      final finish = Completer<void>();
      final started = Completer<void>();
      AssistantMessageEventStream gated(
        Model model,
        Context context, {
        CancelToken? cancelToken,
      }) {
        final stream = AssistantMessageEventStream();
        unawaited(() async {
          started.complete();
          await finish.future;
          stream.push(
            DoneEvent(
              reason: StopReason.stop,
              message: _assistant(model, 'done'),
            ),
          );
          stream.end();
        }());
        return stream;
      }

      final manager = buildManager();
      final openedA = await manager.openSession(
        a,
        config: _config,
        serviceFactory: () => service(streamFunction: gated),
      );
      await openedA.service.sendText('run in background');
      await started.future;
      expect(openedA.service.isStreaming, isTrue);

      await open(manager, b);
      expect(manager.activeId, 'b');
      expect(leases.ownedPaths, {leases.path(a), leases.path(b)});

      finish.complete();
      await openedA.service.waitForIdle();
      await flush();
      expect(openedA.service.isStreaming, isFalse);
      expect(leases.ownedPaths, {leases.path(b)});
    },
  );

  test('a stale create releases its provisional materialized claim', () async {
    final b = await persisted('b');
    // The created service's legacy-empty cleanup must not collect this fixture.
    await (await repo.open(b)).appendMessage(UserMessage.text('keep b'));
    final manager = buildManager();
    final factoryReady = Completer<void>();
    final finishFactory = Completer<void>();
    late AgentService createdService;

    final creating = manager.createSession(
      config: _config,
      serviceFactory: () async {
        createdService = service();
        await createdService.initialize();
        await createdService.materialiseSessionIfNeeded();
        factoryReady.complete();
        await finishFactory.future;
        return createdService;
      },
    );
    await factoryReady.future;
    await open(manager, b);
    finishFactory.complete();
    final created = await creating;

    expect(manager.activeId, 'b');
    expect(manager.sessions.map((session) => session.id), contains(created.id));
    expect(leases.ownedPaths, {leases.path(b)});
  });

  test('a stale disk open releases its provisional claim', () async {
    final a = await persisted('a');
    final b = await persisted('b');
    final gate = Completer<void>();
    FlutterSessionManager.debugOpenSessionGate = (id) async {
      if (id == 'a') await gate.future;
    };
    final manager = buildManager();

    final openingA = open(manager, a);
    await leases.waitForAcquire('a');
    await open(manager, b);
    // B's settled activation can already discard A's still-loading claim.
    expect(leases.ownedPaths, {leases.path(b)});
    gate.complete();
    await openingA;

    expect(manager.activeId, 'b');
    expect(manager.sessions.map((session) => session.id), contains('a'));
    expect(leases.ownedPaths, {leases.path(b)});
  });

  test('close invalidates a late existing-session reacquisition', () async {
    final a = await persisted('a');
    final b = await persisted('b');
    final manager = buildManager();
    await open(manager, a);
    await open(manager, b);
    final gate = leases.gateNext('a');

    final reopening = manager.openSession(
      a,
      config: _config,
      serviceFactory: service,
    );
    await leases.waitForAcquire('a', 2);
    await manager.closeSession('a');
    gate.complete(null);
    await reopening;
    await flush();

    expect(manager.activeId, 'b');
    expect(manager.sessions.map((session) => session.id), isNot(contains('a')));
    expect(leases.ownedPaths, {leases.path(b)});
  });

  test('dispose invalidates a late initial acquisition', () async {
    final a = await persisted('a');
    final manager = buildManager();
    final gate = leases.gateNext('a');
    final opening = open(manager, a);
    await leases.waitForAcquire('a');

    manager.dispose();
    managers.remove(manager);
    gate.complete(null);
    await opening;
    await flush();

    expect(manager.activeId, isNull);
    expect(manager.sessions, isEmpty);
    expect(leases.ownedPaths, isEmpty);
    expect(leases.releaseCalls, contains(leases.path(a)));
  });

  test('a late retry cannot resurrect a closed session claim', () async {
    final a = await persisted('a');
    final b = await persisted('b');
    final manager = buildManager();
    await open(manager, a);
    await open(manager, b);
    final gate = leases.gateNext('a');

    final retry = manager.debugDriveLeaseRetry(a);
    await leases.waitForAcquire('a', 2);
    await manager.closeSession('a');
    gate.complete(null);
    await retry;
    await flush();

    expect(leases.ownedPaths, {leases.path(b)});
    expect(
      leases.releaseCalls.where((path) => path == leases.path(a)),
      hasLength(2),
      reason:
          'the switch released once and the invalidated retry released '
          'its own late claim once',
    );
  });

  test(
    're-selecting a foreign-owned attached session reuses its loaded view',
    () async {
      final a = await persisted('a');
      final b = await persisted('b');
      await leases.installForeign(a);
      final manager = buildManager();
      final attached = await open(manager, a);
      expect(attached.service.isRunningAgentAttached, isTrue);
      final generation = attached.service.loadGeneration;
      await open(manager, b);

      await manager.switchTo('a');

      expect(manager.activeId, 'a');
      expect(attached.service.isRunningAgentAttached, isTrue);
      expect(
        attached.service.loadGeneration,
        generation,
        reason: 'same foreign owner needs no disk reload on switch',
      );
      expect(attached.service.runningAgentOwner?.bootId, 'foreign-boot');
    },
  );

  test(
    'attached service reloads into a writer after foreign release',
    () async {
      final a = await persisted('a');
      final b = await persisted('b');
      await leases.installForeign(a);
      final manager = buildManager();
      final attached = await open(manager, a);
      expect(attached.service.isRunningAgentAttached, isTrue);
      await open(manager, b);
      final generation = attached.service.loadGeneration;

      await leases.releaseForeign(a);
      await manager.switchTo('a');

      expect(manager.activeId, 'a');
      expect(attached.service.isRunningAgentAttached, isFalse);
      expect(attached.service.loadGeneration, greaterThan(generation));
      expect(leases.ownedPaths, {leases.path(a)});
      await attached.service.sendText('local writer after handoff');
      await attached.service.waitForIdle();
      expect(attached.service.error, isNull);
      expect(
        (await env.readTextFile(a.path)).valueOrNull,
        contains('local writer after handoff'),
      );
    },
  );

  test('pre-cached metadata supports later ownership re-resolution', () async {
    final a = await persisted('a');
    final b = await persisted('b');
    final manager = buildManager();
    await open(manager, b);
    await manager.preCacheSession(a, config: _config, serviceFactory: service);
    expect(manager.activeId, 'b');
    expect(leases.ownedPaths, {leases.path(b)});

    await manager.switchTo('a');
    expect(manager.activeId, 'a');
    expect(leases.ownedPaths, {leases.path(a)});
  });

  test(
    'active close falls back through acquisition and releases on final close',
    () async {
      final a = await persisted('a');
      final b = await persisted('b');
      final manager = buildManager();
      await open(manager, a);
      await open(manager, b);

      await manager.closeSession('b');
      expect(manager.activeId, 'a');
      expect(leases.ownedPaths, {leases.path(a)});
      await manager.closeSession('a');
      expect(manager.activeId, isNull);
      expect(leases.ownedPaths, isEmpty);
    },
  );

  testWidgets(
    'heartbeat covers only active and background streaming sessions',
    (tester) async {
      final a = await persisted('a');
      final b = await persisted('b');
      final manager = buildManager();
      final openedA = await open(manager, a);
      openedA.service.isStreaming = true;
      openedA.service.notify();
      await open(manager, b);

      await tester.pump(const Duration(seconds: 5));
      expect(
        leases.heartbeatCalls,
        containsAll([leases.path(a), leases.path(b)]),
      );

      openedA.service.isStreaming = false;
      openedA.service.notify();
      await tester.pump();
      await tester.pump();
      final aBeats = leases.heartbeatCalls
          .where((path) => path == leases.path(a))
          .length;
      await tester.pump(const Duration(seconds: 5));

      expect(
        leases.heartbeatCalls.where((path) => path == leases.path(a)),
        hasLength(aBeats),
      );
      expect(
        leases.heartbeatCalls.where((path) => path == leases.path(b)).length,
        greaterThan(1),
      );
      expect(leases.ownedPaths, {leases.path(b)});
      manager.dispose();
      managers.remove(manager);
    },
  );
}
