// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/cli_session_presence.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/session_lease_host_stub.dart'
    if (dart.library.io) 'package:fa/services/session_lease_host_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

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

AgentService _fakeService(ExecutionEnv env) {
  return AgentService(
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
    sessionsRoot: '/sessions',
    config: _config,
  );
}

final AgentConfig _config = AgentConfig(
  providerKind: 'test',
  modelId: 'test-model',
  baseUrl: 'https://example.com',
  apiKey: '',
);

/// 14:32 wall-clock: fresh leases; stale ones age the file instead.
final DateTime _now = DateTime(2026, 9, 15, 14, 32);

void main() {
  late MemoryExecutionEnv env;
  late FileSessionLeaseStore store;
  late JsonlSessionRepo repo;

  setUp(() {
    debugSingleProcessAppHost = null;
    env = MemoryExecutionEnv(cwd: '/work');
    store = FileSessionLeaseStore(env: env, now: () => _now);
    repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
  });

  FlutterSessionManager manager({FileSessionLeaseStore? lease}) =>
      FlutterSessionManager(
        env: env,
        sessionsRoot: '/sessions',
        leaseStore: lease,
      );

  Future<SessionMetadata> persisted(String name) async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await session.appendSessionName(name);
    return session.getMetadata();
  }

  Future<void> seedLease(
    String sessionPath, {
    String host = 'cli',
    int pid = 999,
    String bootId = 'owner-boot',
  }) async {
    await env.writeFile(
      store.sidecarPath(sessionPath),
      const JsonEncoder.withIndent(' ').convert({
        'host': host,
        'sessionId': 'whatever',
        'pid': pid,
        'bootId': bootId,
        'heartbeatAt': _now.toUtc().toIso8601String(),
        'acquiredAt': _now.toUtc().toIso8601String(),
      }),
    );
  }

  test('Drive backing paths resolve the owner mailbox in the sandbox', () {
    expect(sessionRootAndSlugFromPath('/drive/sessions/--work--/owned.jsonl'), (
      '/sessions',
      '--work--',
    ));
    expect(
      sessionRootAndSlugForPath(
        defaultRoot: '//sessions',
        sessionPath: '/drive/sessions/--work--/owned.jsonl',
        fallbackCwd: '/work',
      ),
      ('//sessions', '--work--'),
    );
  });

  test(
    'single-process app cold start replaces only its previous lease',
    () async {
      debugSingleProcessAppHost = true;
      final meta = await persisted('ios-restart');
      await seedLease(meta.path, host: 'app', pid: 0, bootId: 'previous-app');
      final mgr = manager(lease: store);

      await mgr.openSession(
        meta,
        config: _config,
        serviceFactory: () async => _fakeService(env),
      );

      final fresh = await store.inspect(meta.path);
      expect(fresh.state, LeaseState.live);
      expect(fresh.lease!.host, 'app');
      expect(fresh.lease!.bootId, isNot('previous-app'));
      expect(fresh.lease!.pid, greaterThan(0));
      await mgr.closeSession(meta.id);
    },
  );

  test('single-process app still respects a live CLI lease', () async {
    debugSingleProcessAppHost = true;
    final meta = await persisted('cli-still-live');
    await seedLease(meta.path);
    final mgr = manager(lease: store);

    final opened = await mgr.openSession(
      meta,
      config: _config,
      serviceFactory: () async => _fakeService(env),
    );
    expect(opened.service.isRunningAgentAttached, isTrue);
    expect(opened.service.runningAgentOwner?.pid, 999);
    expect(mgr.active?.id, meta.id);
    expect((await store.inspect(meta.path)).lease!.bootId, 'owner-boot');
    mgr.dispose();
  });

  test(
    'AC4: a free session is acquired on open-for-drive and released on close',
    () async {
      final meta = await persisted('free');
      final mgr = manager(lease: store);
      await mgr.openSession(
        meta,
        config: _config,
        serviceFactory: () async => _fakeService(env),
      );
      final live = await store.inspect(meta.path);
      expect(live.state, LeaseState.live);
      expect(live.lease!.host, 'app');
      expect(live.lease!.bootId, isNot('owner-boot'));

      await mgr.closeSession(meta.id);
      expect((await store.inspect(meta.path)).state, LeaseState.free);
    },
  );

  test('AC2/AC6: a live lease opens the ordinary chat with input forwarding '
      'and no local writer', () async {
    final meta = await persisted('owned');
    final ownerSession = await repo.open(meta);
    await ownerSession.appendMessage(UserMessage.text('from the owner'));
    await seedLease(meta.path);
    final bytesBefore = (await env.readTextFile(meta.path)).valueOrNull;
    var factoryCalls = 0;
    final mgr = manager(lease: store);

    final opened = await mgr.openSession(
      meta,
      config: _config,
      serviceFactory: () async {
        factoryCalls++;
        return _fakeService(env);
      },
    );
    expect(factoryCalls, 1);
    expect(opened.service.isRunningAgentAttached, isTrue);
    expect(opened.service.messages.single.content, 'from the owner');

    await opened.service.sendText('continue on the owner');
    expect(opened.service.messages, hasLength(1), reason: 'no local turn');
    final fabric = FileMessagingRepository(
      env: env,
      root: '/sessions/--work--/messages',
    );
    final mail = await fabric.peek('${meta.id}/main');
    expect(mail.single.text, 'continue on the owner');
    expect(mail.single.kind, AgentMessageKind.user);
    expect((await env.readTextFile(meta.path)).valueOrNull, bytesBefore);

    await ownerSession.appendMessage(
      AssistantMessage(
        content: [TextContent(text: 'owner answer')],
        api: 'test-api',
        provider: 'test',
        model: 'test-model',
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: DateTime.now(),
      ),
    );
    await opened.service.loadSession(meta);
    expect(opened.service.messages.last.content, 'owner answer');
    final still = await store.inspect(meta.path);
    expect(still.state, LeaseState.live);
    expect(still.lease!.bootId, 'owner-boot');
    expect(still.lease!.pid, 999);
    mgr.dispose();
  });

  test('attached input writes through the opened service Drive env', () async {
    final meta = await persisted('owned-drive-env');
    final ownerSession = await repo.open(meta);
    await ownerSession.appendMessage(UserMessage.text('from the owner'));
    await seedLease(meta.path);
    final serviceEnv = MemoryExecutionEnv(cwd: '/work');
    await serviceEnv.writeFile(
      meta.path,
      (await env.readTextFile(meta.path)).getOrThrow(),
    );
    final mgr = manager(lease: store);

    final opened = await mgr.openSession(
      meta,
      config: _config,
      serviceFactory: () async => _fakeService(serviceEnv),
    );
    await opened.service.sendText('through the service env');

    const root = '/sessions/--work--/messages';
    final remote = FileMessagingRepository(env: serviceEnv, root: root);
    expect(await remote.peek('${meta.id}/main'), hasLength(1));
    final managerLocal = FileMessagingRepository(env: env, root: root);
    expect(await managerLocal.peek('${meta.id}/main'), isEmpty);
    mgr.dispose();
  });

  test('boot resumes the owner-driven chat without a fresh stopgap', () async {
    final meta = await persisted('owned-at-boot');
    await seedLease(meta.path, host: 'app', pid: 0);
    final mgr = manager(lease: store);
    var freshSessions = 0;

    final opened = await mgr.createOrResumeSession(
      config: _config,
      createFactory: () async {
        freshSessions++;
        return _fakeService(env);
      },
      openFactory: () async => _fakeService(env),
    );

    expect(opened.id, meta.id);
    expect(opened.service.isRunningAgentAttached, isTrue);
    expect(freshSessions, 0);
    mgr.dispose();
  });

  test(
    'boot cleanup cannot trash the fresh session during materialise',
    () async {
      final service = _fakeService(env);
      await service.initialize();
      await service.materialiseSessionIfNeeded();
      await service.debugCleanupLegacyEmptySessions();
      await service.session!.appendSessionName('still here');
      final metadata = await service.session!.getMetadata();
      final text = (await env.readTextFile(metadata.path)).valueOrNull!;
      expect(text, startsWith('{"type":"session"'));
      expect(text, contains('still here'));
      service.dispose();
    },
  );

  test(
    'first materialise claims ownership before another device opens',
    () async {
      final mgr = manager(lease: store);
      final created = await mgr.createSession(
        config: _config,
        serviceFactory: () async => _fakeService(env),
      );
      expect(await repo.list(), isEmpty, reason: 'JSONL is still lazy');

      await created.service.sendText('first turn');
      // Cross-ref: session_lease_lifecycle_test pins the SAME per-turn
      // contract (turn end releases; no idle heartbeat).
      await created.service.waitForIdle();
      final metadata = (await repo.list()).single;
      final owner = await store.inspect(metadata.path);
      expect(
        owner.state,
        LeaseState.free,
        reason: 'turn end releases the lease (per-turn contract)',
      );

      // A second device may open now that the lease was released: it
      // becomes the fresh writer rather than a viewer of an idle claim.
      final second = manager(lease: store);
      final attached = await second.openSession(
        metadata,
        config: _config,
        serviceFactory: () async => _fakeService(env),
      );
      expect(attached.service.isRunningAgentAttached, isFalse);
      expect((await store.inspect(metadata.path)).state, LeaseState.live);
      second.dispose();
      mgr.dispose();
    },
  );

  test('AC7: an expired lease is re-acquired fresh for the app', () async {
    final meta = await persisted('deadowner');
    await seedLease(meta.path);
    env.setMtime(
      store.sidecarPath(meta.path),
      _now.subtract(const Duration(seconds: 20)).millisecondsSinceEpoch,
    );
    final mgr = manager(lease: store);
    await mgr.openSession(
      meta,
      config: _config,
      serviceFactory: () async => _fakeService(env),
    );
    final fresh = await store.inspect(meta.path);
    expect(fresh.state, LeaseState.live);
    expect(fresh.lease!.host, 'app');
    expect(fresh.lease!.bootId, isNot('owner-boot'));
    await mgr.closeSession(meta.id);
  });

  test(
    'AC2: the ordinary composer mails the owner with Fa.app attribution',
    () async {
      final meta = await persisted('owned');
      final fabric = FileMessagingRepository(
        env: env,
        root: '/sessions/--work--/messages',
      );
      final channel = FileSessionInputChannel(repository: fabric);
      await channel.send(meta.id, 'hello from the viewer');

      final mail = await fabric.peek('${meta.id}/main');
      expect(mail, hasLength(1));
      expect(mail.single.fromId, 'Fa.app user');
      expect(mail.single.kind, AgentMessageKind.user);
      expect(mail.single.text, 'hello from the viewer');
    },
  );

  test('AC8: no lease store — a live sidecar does NOT block the open '
      '(legacy behavior byte-identical)', () async {
    final meta = await persisted('legacy');
    await seedLease(meta.path);
    final mgr = manager();
    final managed = await mgr.openSession(
      meta,
      config: _config,
      serviceFactory: () async => _fakeService(env),
    );
    expect(managed.id, meta.id);
    expect(mgr.activeId, meta.id);
  });

  test(
    'AC3 (#2138 HOLE-2): a publish failure on an enforceable backend '
    'refuses the drive loudly (LeaseRefusedException, factory never runs)',
    () async {
      final meta = await persisted('unprovable');
      var factoryCalls = 0;
      final mgr = FlutterSessionManager(
        env: env,
        sessionsRoot: '/sessions',
        leaseStore: store,
      );

      // The sidecar path is a DIRECTORY: the atomic publish (temp write
      // is fine, the rename lands on a directory) fails on every leg —
      // the enforceable MemoryFileSystem cannot prove the session free.
      await env.createDir(store.sidecarPath(meta.path));

      await expectLater(
        mgr.openSession(
          meta,
          config: _config,
          serviceFactory: () async {
            factoryCalls++;
            return _fakeService(env);
          },
        ),
        throwsA(isA<LeaseRefusedException>()),
      );
      expect(factoryCalls, 0, reason: 'no AgentService, no second writer');
      expect(mgr.activeId, isNot(meta.id));
    },
  );

  test('AC4 (#2138 HOLE-1): the bootstrap-shaped construction carries a WIRED '
      'lease store on desktop — the app can never again drive unleased '
      'because nobody built the store', () async {
    // The exact shape every production bootstrap uses (main.dart,
    // app_boot.dart): no explicit store — the policy helper decides.
    final bootstrapped = FlutterSessionManager(
      env: env,
      sessionsRoot: '/sessions',
      leaseStore: defaultLeaseStore(env),
    );
    expect(bootstrapped.leaseStore, isNotNull);

    // And the wiring is live enforcement, not a decoration: a drive-open
    // through the default store acquires the sidecar.
    final meta = await persisted('wired');
    await bootstrapped.openSession(
      meta,
      config: _config,
      serviceFactory: () async => _fakeService(env),
    );
    expect(
      (await bootstrapped.leaseStore!.inspect(meta.path)).state,
      LeaseState.live,
    );
    await bootstrapped.closeSession(meta.id);
  });

  test(
    'AC4 (#2138 HOLE-1): a null store proceeds BUT says so loudly',
    () async {
      final meta = await persisted('nostore');
      await seedLease(meta.path);
      final warnings = <String>[];
      final previous = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) warnings.add(message);
      };
      try {
        final mgr = manager(); // leaseStore: null — web / test-only path.
        final managed = await mgr.openSession(
          meta,
          config: _config,
          serviceFactory: () async => _fakeService(env),
        );
        expect(managed.id, meta.id);
      } finally {
        debugPrint = previous;
      }
      expect(
        warnings.join('\n'),
        contains('no lease store'),
        reason: 'store-null must never degrade silently again',
      );
    },
  );

  testWidgets('AC4 (#2138): disposing the manager releases the drive lease and '
      'cancels the heartbeat — no pending timer survives teardown', (
    tester,
  ) async {
    final meta = await persisted('lifecycle');
    final mgr = manager(lease: store);
    await mgr.openSession(
      meta,
      config: _config,
      serviceFactory: () async => _fakeService(env),
    );
    expect((await store.inspect(meta.path)).state, LeaseState.live);

    // Walk away WITHOUT closeSession (the boot/test teardown shape).
    // The service's own external-session watcher timer is disposed
    // first (pre-existing shape — boot_flows_test does the same), so
    // the binding's !timersPending invariant at test end isolates the
    // MANAGER's lease heartbeat: dispose must release the lease AND
    // kill the 5s heartbeat timer.
    mgr.dispose();
    expect((await store.inspect(meta.path)).state, LeaseState.free);
    for (final s in mgr.sessions) {
      s.service.dispose();
    }
  });
}
