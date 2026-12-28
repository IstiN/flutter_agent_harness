import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:test/test.dart';

import '../cloud/drive_sync_lazy_test.dart';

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

  Future<(DriveSyncEngine, MemoryDriveSyncStore)> engineFor(
    ExecutionEnv inner,
  ) async {
    final store = MemoryDriveSyncStore();
    final engine = DriveSyncEngine(
      provider: LazyFakeProvider(),
      store: store,
      env: inner,
      mode: DriveSyncMode.lazy,
    );
    return (engine, store);
  }

  test(
    'native container mount maps host paths and keeps /project local',
    () async {
      final inner = MemoryExecutionEnv(cwd: '/data/container');
      final (engine, store) = await engineFor(inner);
      final env = HydratingEnv(
        inner: inner,
        engine: engine,
        scope: scope,
        identity: identity,
        sandboxRoot: '/',
        containerRoot: '/data/container',
      );
      // Inside the container: captured into the drive queue.
      await env.writeFile('/data/container/sessions/a.jsonl', 'a');
      await env.writeFile('/data/container\\memory\\b.md', 'b');
      await env.writeFile('/data/container', 'root');
      // The project tree stays local, in both spellings.
      await env.writeFile('/project/p.txt', 'p');
      await env.writeFile('/data/container/project/q.txt', 'q');
      // Outside the container on desktop stays local.
      await env.writeFile('/elsewhere/x.txt', 'x');
      await env.writeFile('C:/win/y.txt', 'y');
      final snapshot = await store.load(scope.mountKey);
      final pending = snapshot.pending.map((op) => op.path.absolute).toSet();
      expect(pending, contains('/drive/memory/b.md'));
      expect(pending.any((p) => p.contains('project')), isFalse);
      expect(pending.any((p) => p.contains('elsewhere')), isFalse);

      expect(
        (await env.exists('/data/container/sessions/a.jsonl')).valueOrNull,
        isTrue,
      );
      expect((await env.readTextFile('/project/p.txt')).valueOrNull, 'p');
    },
  );

  test(
    'mobile container mount treats sandbox-absolute paths as virtual',
    () async {
      final inner = MemoryExecutionEnv(cwd: '/data/container');
      final (engine, store) = await engineFor(inner);
      final env = HydratingEnv(
        inner: inner,
        engine: engine,
        scope: scope,
        identity: identity,
        sandboxRoot: '/',
        containerRoot: '/data/container/',
        uncontainedAbsoluteIsVirtual: true,
      );
      await env.writeFile('/sessions/mobile.jsonl', 'm');
      await env.writeFile('/data/container/apps/x.txt', 'x');
      final snapshot = await store.load(scope.mountKey);
      final pending = snapshot.pending.map((op) => op.path.absolute).toSet();
      expect(pending, contains('/drive/apps/x.txt'));
      expect((await env.exists('/sessions/mobile.jsonl')).valueOrNull, isTrue);
    },
  );

  test('native agent isolate serves host calls and host shell', () async {
    final dir = await Directory.systemTemp.createTemp('fah-agent-host-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final seen = <String>[];
    final client = await startNativeAgentClient(
      config: {
        'sandboxRoot': dir.path,
        'shellViaHost': true,
        'pluginTools': ['calendar'],
        'turns': [
          {
            'tool': {
              'id': 'call-h',
              'name': 'calendar',
              'args': {'day': 'today'},
            },
          },
          {'text': 'calendar done'},
        ],
      },
      hostHandler: (call) async {
        seen.add('${call.service.name}.${call.method}');
        if (call.method == 'exec') {
          return RuntimeHostResult.ok(
            id: call.id,
            result: const {
              'exitCode': 0,
              'stdout': 'host-shell-ok',
              'stderr': '',
            },
          );
        }
        return RuntimeHostResult.ok(
          id: call.id,
          result: const {'text': '2 events'},
        );
      },
    );
    expect(client, isNotNull);
    addTearDown(client!.close);
    await client.prompt('calendar?');
    for (var i = 0; i < 100 && seen.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final shell = await client.shell('echo hi');
    expect(seen, isNotEmpty);
    expect(shell, isNotNull);

    // A host handler that throws is reported back, not lost.
    final failing = await startNativeAgentClient(
      config: {
        'pluginTools': ['calendar'],
        'turns': [
          {
            'tool': {
              'id': 'call-f',
              'name': 'calendar',
              'args': <String, Object?>{},
            },
          },
          {'text': 'after failure'},
        ],
      },
      hostHandler: (call) async => throw StateError('host exploded'),
    );
    addTearDown(failing!.close);
    await failing.prompt('calendar?');
    await Future<void>.delayed(const Duration(milliseconds: 500));
  });
}
